import Foundation
import llama

enum LlamaMovieRanking {
    private static let backend: Void = llama_backend_init()
    private static let contextSize = 2_048
    private static let batchSize = 256
    private static let outputLimit = 8

    static func rank(_ input: AssistantRankingInput, file: URL, style: AssistantModelAsset.ChatStyle) throws -> Int? {
        _ = backend
        var parameters = llama_model_default_params()
        #if !targetEnvironment(simulator)
        parameters.n_gpu_layers = 99
        #endif
        guard let model = llama_model_load_from_file(file.path, parameters) else { throw Failure.modelLoad }
        defer { llama_model_free(model) }
        guard let vocabulary = llama_model_get_vocab(model) else { throw Failure.modelLoad }
        try Task.checkCancellation()

        var tokens: [llama_token] = []
        for limit in [95, 40, 0] {
            tokens = try tokenize(prompt(input.prompt(overviewLimit: limit), style: style), vocabulary: vocabulary)
            if tokens.count + outputLimit <= contextSize { break }
        }
        guard !tokens.isEmpty, tokens.count + outputLimit <= contextSize else { return nil }
        var settings = llama_context_default_params()
        settings.n_ctx = UInt32(contextSize)
        settings.n_batch = UInt32(batchSize)
        settings.n_ubatch = UInt32(batchSize)
        settings.n_threads = Int32(min(ProcessInfo.processInfo.activeProcessorCount, 4))
        settings.n_threads_batch = settings.n_threads
        guard let context = llama_init_from_model(model, settings) else { throw Failure.contextLoad }
        defer { llama_free(context) }
        guard let batch = llama_batch_ext_init(context) else { throw Failure.contextLoad }
        defer { llama_batch_ext_free(batch) }

        let literals = input.allowedChoices.map { "\"\($0)\"" }.joined(separator: " | ")
        guard let sampler = llama_sampler_chain_init(llama_sampler_chain_default_params()) else {
            throw Failure.decoding
        }
        defer { llama_sampler_free(sampler) }
        guard let grammar = llama_sampler_init_grammar(vocabulary, "root ::= " + literals, "root") else {
            throw Failure.decoding
        }
        llama_sampler_chain_add(sampler, grammar)
        guard let greedy = llama_sampler_init_greedy() else { throw Failure.decoding }
        llama_sampler_chain_add(sampler, greedy)

        for offset in stride(from: 0, to: tokens.count, by: batchSize) {
            let end = min(offset + batchSize, tokens.count)
            try decode(tokens[offset..<end], position: offset, batch: batch, context: context)
        }

        var answer = [UInt8]()
        for step in 0..<outputLimit {
            try Task.checkCancellation()
            let token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocabulary, token) { break }
            guard token >= 0 else { throw Failure.decoding }
            var piece = [CChar](repeating: 0, count: 32)
            let length = llama_token_to_piece(vocabulary, token, &piece, 32, 0, false)
            guard length > 0 else { throw Failure.decoding }
            answer.append(contentsOf: piece.prefix(Int(length)).map(UInt8.init(bitPattern:)))
            try decode([token][...], position: tokens.count + step, batch: batch, context: context)
        }
        return input.choice(in: String(decoding: answer, as: UTF8.self))
    }

    private static func tokenize(_ text: String, vocabulary: OpaquePointer) throws -> [llama_token] {
        let capacity = text.utf8.count + 8
        var tokens = [llama_token](repeating: 0, count: capacity)
        let count = llama_tokenize(vocabulary, text, Int32(text.utf8.count), &tokens, Int32(capacity), true, true)
        guard count > 0 else { throw Failure.tokenization }
        return Array(tokens.prefix(Int(count)))
    }

    private static func decode(_ tokens: ArraySlice<llama_token>, position: Int,
                               batch: OpaquePointer, context: OpaquePointer) throws {
        try Task.checkCancellation()
        llama_batch_ext_clear(batch)
        for (index, token) in tokens.enumerated() {
            let batchIndex = llama_batch_ext_add_token(batch, 0, token)
            var tokenPosition = Int32(position + index)
            guard batchIndex >= 0, llama_batch_ext_set_pos(batch, batchIndex, &tokenPosition),
                  llama_batch_ext_set_output_logits(batch, batchIndex, index == tokens.count - 1) else {
                throw Failure.decoding
            }
        }
        guard llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else { throw Failure.decoding }
    }

    private static func prompt(_ input: String, style: AssistantModelAsset.ChatStyle) -> String {
        switch style {
        case .qwen:
            "<|im_start|>user\n\(input)<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
        case .chatML:
            "<|im_start|>user\n\(input)<|im_end|>\n<|im_start|>assistant\n"
        case .gemma:
            "<|turn>user\n\(input)<turn|>\n<|turn>model\n"
        case .mistral:
            "[INST]\(input)[/INST]"
        }
    }

    private enum Failure: Error {
        case modelLoad, contextLoad, tokenization, decoding
    }
}

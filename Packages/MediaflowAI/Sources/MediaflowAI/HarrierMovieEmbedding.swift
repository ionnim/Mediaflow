#if canImport(llama)
import Foundation
import llama

final class HarrierMovieEmbedding {
    private let model: OpaquePointer
    private let context: OpaquePointer
    private let batch: OpaquePointer
    private let vocabulary: OpaquePointer
    let backend: String
    private static let contextSize = 1_024

    init(file: URL, execution: AssistantExecution = .accelerated) throws {
        LlamaMovieRanking.prepareBackend()
        let metal = LlamaMovieRanking.usesMetal(execution)
        guard let model = LlamaMovieRanking.loadModel(file: file, metal: metal) else { throw Failure.model }
        guard let vocabulary = llama_model_get_vocab(model), llama_model_n_embd_out(model) == 1024 else {
            llama_model_free(model)
            throw Failure.model
        }
        var settings = llama_context_default_params()
        settings.n_ctx = UInt32(Self.contextSize)
        settings.n_batch = UInt32(Self.contextSize)
        settings.n_ubatch = UInt32(Self.contextSize)
        settings.embeddings = true
        settings.pooling_type = LLAMA_POOLING_TYPE_LAST
        settings.attention_type = LLAMA_ATTENTION_TYPE_CAUSAL
        settings.offload_kqv = metal
        settings.op_offload = metal
        settings.n_threads = Int32(min(ProcessInfo.processInfo.activeProcessorCount, 4))
        settings.n_threads_batch = settings.n_threads
        guard let context = llama_init_from_model(model, settings) else {
            llama_model_free(model)
            throw Failure.model
        }
        guard let batch = llama_batch_ext_init(context) else {
            llama_free(context)
            llama_model_free(model)
            throw Failure.model
        }
        self.model = model
        self.vocabulary = vocabulary
        self.context = context
        self.batch = batch
        backend = metal ? "llama.cpp · Metal / CPU" : "llama.cpp · CPU"
    }

    deinit {
        llama_batch_ext_free(batch)
        llama_free(context)
        llama_model_free(model)
    }

    func vector(text: String) throws -> [Float] {
        var tokens = try LlamaMovieRanking.tokenize(text, vocabulary: vocabulary, parseSpecialTokens: false)
        let end = llama_vocab_eos(vocabulary)
        guard end >= 0 else { throw Failure.model }
        if tokens.last != end { tokens.append(end) }
        guard tokens.count <= Self.contextSize else { throw Failure.input }
        if let memory = llama_get_memory(context) { llama_memory_clear(memory, false) }
        try LlamaMovieRanking.decode(tokens[...], position: 0, batch: batch, context: context, checkCancellation: false)
        guard let values = llama_get_embeddings_seq(context, 0) else { throw Failure.output }
        let vector = Array(UnsafeBufferPointer(start: values, count: Int(llama_model_n_embd_out(model))))
        let normalized = AssistantInference.normalized(vector)
        guard !normalized.isEmpty else { throw Failure.output }
        return normalized
    }

    private enum Failure: Error {
        case model, input, output
    }
}

#endif

#if canImport(CLiteRTLM)
import CLiteRTLM
import Foundation

enum LiteMovieRanking {
    private static let contextSize = 8_192

    static func rank(_ input: AssistantRankingInput, file: URL, execution: AssistantExecution,
                     bytes: Int64, metrics: AssistantRunMetrics?, packing: AssistantCandidatePacking) async throws -> Int? {
        let load = metrics?.begin(.modelLoad)
        let cache = try AssistantInference.prepareCache(for: file)
        let (handle, backend) = try withBackend(execution) { backend in
            let settings = try create("engine settings") {
                litert_lm_engine_settings_create(file.path, backend, nil, nil, $0)
            }
            defer { litert_lm_engine_settings_delete(settings) }
            try check(litert_lm_engine_settings_set_max_num_tokens(settings, Int32(contextSize)), "context length")
            try check(litert_lm_engine_settings_set_cache_dir(settings, cache.path), "cache directory")
            return try create("engine") { litert_lm_engine_create(settings, $0) }
        }
        let engine = Engine(handle)
        if let load { metrics?.end(.modelLoad, since: load) }
        metrics?.ranking(backend: backend, bytes: bytes, context: contextSize)
        if packing == .detailed {
            let tokenize = metrics?.begin(.tokenize)
            // Leave room for the runtime's conversation template as well as the numeric answer.
            let prompt = try await input.recommendationPrompt(contextBudget: contextSize - 128) {
                try engine.tokenCount(for: $0)
            }
            if let tokenize { metrics?.end(.tokenize, since: tokenize) }
            guard let prompt else { return nil }
            let candidates = input.replacingCandidates(with: Array(input.candidates.prefix(prompt.candidates)))
            metrics?.ranking(candidates: prompt.candidates)
            metrics?.pass(candidates: prompt.candidates, inputTokens: prompt.tokens)
            let result = try await choose(candidates, prompt: prompt.text, engine: engine,
                                          outputLimit: AssistantRecommendationLimits.outputTokens)
            metrics?.didReadPass()
            return result
        }
        return try await input.rankInGroups(size: 24) { group in
            metrics?.pass(candidates: group.candidates.count)
            let start = metrics?.begin(.prefill)
            defer { if let start { metrics?.end(.prefill, since: start) } }
            let answer = try await choose(group, prompt: group.prompt(), engine: engine, outputLimit: 12)
            metrics?.didReadPass()
            return answer
        }
    }

    private static func choose(_ input: AssistantRankingInput, prompt: String, engine: Engine, outputLimit: Int) async throws -> Int? {
        try Task.checkCancellation()
        let session = try create("session settings", litert_lm_session_config_create)
        defer { litert_lm_session_config_delete(session) }
        let sampler = try create("sampler") { litert_lm_sampler_params_create(kLiteRtLmSamplerTypeTopP, $0) }
        defer { litert_lm_sampler_params_delete(sampler) }
        try check(litert_lm_sampler_params_set_top_k(sampler, 1), "greedy sampler")
        try check(litert_lm_session_config_set_sampler_params(session, sampler), "session sampler")

        let config = try create("conversation settings", litert_lm_conversation_config_create)
        defer { litert_lm_conversation_config_delete(config) }
        try check(litert_lm_conversation_config_set_session_config(config, session), "conversation session")
        try check(litert_lm_conversation_config_set_constraint_provider(config, kLiteRtLmConstraintProviderTypeLlGuidance),
                  "constraint provider")
        try check(litert_lm_conversation_config_set_enable_constrained_decoding(config, true), "constrained decoding")
        let conversation = Conversation(engine: engine, handle: try create("conversation") {
            litert_lm_conversation_create(engine.handle, config, $0)
        })

        let options = try create("response settings", litert_lm_conversation_optional_args_create)
        defer { litert_lm_conversation_optional_args_delete(options) }
        let thinking = try create("thinking settings", litert_lm_thinking_config_create)
        defer { litert_lm_thinking_config_delete(thinking) }
        try check(litert_lm_thinking_config_set_enable_thinking(thinking, false), "thinking mode")
        try check(litert_lm_conversation_optional_args_set_thinking_config(options, thinking), "response thinking mode")
        try check(litert_lm_conversation_optional_args_set_max_output_tokens(options, Int32(outputLimit)), "output limit")
        let pattern = "(" + input.allowedChoices.joined(separator: "|") + ")"
        try check(litert_lm_conversation_optional_args_set_constraint(options, kLiteRtLmConstraintTypeRegex, pattern),
                  "choice format")

        let message = try JSONSerialization.data(withJSONObject: [
            "role": "user", "content": [["type": "text", "text": prompt]],
        ])
        let text = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try conversation.send(String(decoding: message, as: UTF8.self), options: options)
        } onCancel: {
            conversation.cancel()
        }
        try Task.checkCancellation()
        return input.choice(in: text)
    }

    final class Embedder {
        private let engine: OpaquePointer
        let backend: String

        init(file: URL, execution: AssistantExecution = .accelerated) throws {
            let cache = try AssistantInference.prepareCache(for: file)
            let (handle, backend) = try withBackend(execution) { backend in
                let settings = try create("embedding settings") {
                    litert_lm_embedding_engine_settings_create(file.path, backend, nil, nil, $0)
                }
                defer { litert_lm_embedding_engine_settings_delete(settings) }
                try check(litert_lm_embedding_engine_settings_set_cache_dir(settings, cache.path), "embedding cache")
                return try create("embedding engine") { litert_lm_embedding_engine_create(settings, $0) }
            }
            engine = handle
            self.backend = backend
        }

        deinit { litert_lm_embedding_engine_delete(engine) }

        func vector(for text: String) throws -> [Float] {
            let bytes = Data(text.utf8)
            let content = try create("embedding input") { out in
                bytes.withUnsafeBytes { litert_lm_input_data_create(kLiteRtLmInputDataTypeText, $0.baseAddress, $0.count, out) }
            }
            defer { litert_lm_input_data_delete(content) }
            var input: OpaquePointer? = content
            let options = try create("embedding options", litert_lm_embedding_options_create)
            defer { litert_lm_embedding_options_delete(options) }
            let result = try create("embedding") {
                litert_lm_embedding_engine_compute_embedding(engine, &input, 1, options, $0)
            }
            defer { litert_lm_embedding_response_delete(result) }
            var count = 0
            var values: UnsafePointer<Float>?
            try check(litert_lm_embedding_response_get_size(result, &count), "embedding size")
            try check(litert_lm_embedding_response_get_values(result, &values), "embedding values")
            guard let values, count > 0 else { throw Failure(operation: "empty embedding", status: nil) }
            return Array(UnsafeBufferPointer(start: values, count: count))
        }
    }

    private final class Engine {
        let handle: OpaquePointer
        init(_ handle: OpaquePointer) { self.handle = handle }
        deinit { litert_lm_engine_delete(handle) }

        func tokenCount(for text: String) throws -> Int {
            let result = try create("tokenization") { litert_lm_engine_tokenize(handle, text, $0) }
            defer { litert_lm_tokenize_result_delete(result) }
            var count = 0
            try check(litert_lm_tokenize_result_get_num_tokens(result, &count), "token count")
            return count
        }
    }

    // Both send and cancellation retain the engine until their native calls finish.
    private final class Conversation: @unchecked Sendable {
        private let handle: OpaquePointer
        private let engine: Engine

        init(engine: Engine, handle: OpaquePointer) {
            self.engine = engine
            self.handle = handle
        }
        deinit { litert_lm_conversation_delete(handle) }

        func cancel() { _ = litert_lm_conversation_cancel_process(handle) }

        func send(_ message: String, options: OpaquePointer) throws -> String {
            let response = try create("generate") {
                litert_lm_conversation_send_message(handle, message, nil, options, $0)
            }
            defer { litert_lm_json_response_delete(response) }
            var value: UnsafePointer<CChar>?
            try check(litert_lm_json_response_get_string(response, &value), "response")
            guard let value else { return "" }
            let data = Data(String(cString: value).utf8)
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if let text = object?["content"] as? String { return text }
            let parts = object?["content"] as? [[String: Any]]
            return parts?.compactMap { $0["text"] as? String }.joined() ?? ""
        }
    }

    private static func withBackend<T>(_ execution: AssistantExecution, _ create: (String) throws -> T) throws -> (T, String) {
        #if !targetEnvironment(simulator)
        if execution == .accelerated {
            do {
                return (try create("gpu"), "LiteRT-LM · GPU / CPU")
            } catch {
                try Task.checkCancellation()
            }
        }
        #endif
        return (try create("cpu"), "LiteRT-LM · CPU")
    }

    private static func create(_ operation: String,
                               _ body: (UnsafeMutablePointer<OpaquePointer?>) -> LiteRtLmStatusCode) throws -> OpaquePointer {
        var value: OpaquePointer?
        try check(body(&value), operation)
        guard let value else { throw Failure(operation: operation, status: nil) }
        return value
    }

    private static func check(_ status: LiteRtLmStatusCode, _ operation: String) throws {
        guard status == kLiteRtLmStatusOk else {
            litert_lm_clear_last_error()
            throw Failure(operation: operation, status: Int(status.rawValue))
        }
    }

    private struct Failure: Error, CustomStringConvertible {
        let operation: String
        let status: Int?
        var description: String { "LiteRT-LM \(operation) (\(status.map(String.init) ?? "missing result"))" }
    }
}

#endif

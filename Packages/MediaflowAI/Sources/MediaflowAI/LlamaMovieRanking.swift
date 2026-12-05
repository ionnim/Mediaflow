import CryptoKit
import Foundation
import llama

enum LlamaMovieRanking {
    private static let backend: Void = llama_backend_init()
    static let defaultContextSize = 8_192
    private static let profileTokenLimit = 4_096
    private static let candidateTokenBudget = 3_000
    private static let batchSize = 256
    private static let outputLimit = 8

    private struct CandidateLayout {
        let maximum: Int
        let titleLimit: Int
        let plotLimits: [Int]
        let includesSecondaryGenre: Bool

        init?(_ packing: AssistantCandidatePacking) {
            switch packing {
            case .compact:
                self.init(maximum: 100, titleLimit: 42, plotLimits: [70, 55, 42, 32], includesSecondaryGenre: false)
            case .detailed:
                self.init(maximum: 36, titleLimit: 64, plotLimits: [180, 145, 115, 85], includesSecondaryGenre: true)
            case .adaptive, .fixedGroups:
                return nil
            }
        }

        private init(maximum: Int, titleLimit: Int, plotLimits: [Int], includesSecondaryGenre: Bool) {
            self.maximum = maximum
            self.titleLimit = titleLimit
            self.plotLimits = plotLimits
            self.includesSecondaryGenre = includesSecondaryGenre
        }
    }

    static func prepareBackend() { _ = backend }

    static func usesMetal(_ execution: AssistantExecution) -> Bool {
        #if targetEnvironment(simulator)
        false
        #else
        execution == .accelerated && llama_supports_gpu_offload()
        #endif
    }

    static func loadModel(file: URL, metal: Bool) -> OpaquePointer? {
        prepareBackend()
        var parameters = llama_model_default_params()
        if metal {
            parameters.n_gpu_layers = 99
            return llama_model_load_from_file(file.path, parameters)
        }
        parameters.n_gpu_layers = 0
        var offloadDevices: [OpaquePointer?] = [nil]
        return offloadDevices.withUnsafeMutableBufferPointer { devices in
            parameters.devices = devices.baseAddress
            return llama_model_load_from_file(file.path, parameters)
        }
    }

    static func rank(_ input: AssistantRankingInput, file: URL, style: AssistantModelAsset.ChatStyle,
                     execution: AssistantExecution, bytes: Int64, metrics: AssistantRunMetrics?,
                     packing: AssistantCandidatePacking, profileCache: URL?, weightsDigest: String,
                     contextSize: Int) async throws -> Int? {
        let metal = usesMetal(execution)
        metrics?.ranking(backend: metal ? "llama.cpp · Metal / CPU" : "llama.cpp · CPU", bytes: bytes, context: contextSize)
        let load = metrics?.begin(.modelLoad)
        guard let model = loadModel(file: file, metal: metal) else { throw Failure.modelLoad }
        defer { llama_model_free(model) }
        if let load { metrics?.end(.modelLoad, since: load) }
        guard let vocabulary = llama_model_get_vocab(model) else { throw Failure.modelLoad }
        try Task.checkCancellation()

        let (context, batch) = try makeContext(model: model, metal: metal, size: contextSize, metrics: metrics)
        defer { llama_free(context) }
        defer { llama_batch_ext_free(batch) }

        let prepare = metrics?.begin(.tokenize)
        let profile = try prepareProfile(input, cache: profileCache, weightsDigest: weightsDigest,
                                         style: style, vocabulary: vocabulary)
        if let layout = CandidateLayout(packing) {
            let request = try packedRequest(input, layout: layout, style: style, vocabulary: vocabulary,
                                            profile: profile, contextSize: contextSize)
            if let prepare { metrics?.end(.tokenize, since: prepare) }
            metrics?.ranking(candidates: request?.input.candidates.count ?? 0)
            guard let request else { return nil }
            return try choose(request.input, tokens: request.tokens, vocabulary: vocabulary, batch: batch,
                              context: context, metrics: metrics, packing: packing, profile: profile)
        }
        let size = packing == .fixedGroups ? 32 : try groupSize(input, style: style, vocabulary: vocabulary,
                                                               profile: profile, contextSize: contextSize)
        if let prepare { metrics?.end(.tokenize, since: prepare) }
        return try await input.rankInGroups(size: size) { group in
            if let memory = llama_get_memory(context) { llama_memory_clear(memory, false) }
            let tokenize = metrics?.begin(.tokenize)
            let tokens = try fittingTokens(group, style: style, vocabulary: vocabulary, profile: profile, contextSize: contextSize)
            if let tokenize { metrics?.end(.tokenize, since: tokenize) }
            guard let tokens else { return nil }
            return try choose(group, tokens: tokens, vocabulary: vocabulary, batch: batch, context: context,
                              metrics: metrics, packing: packing, profile: profile)
        }
    }

    static func prepareCachedProfile(_ input: AssistantRankingInput, file: URL, style: AssistantModelAsset.ChatStyle,
                                     execution: AssistantExecution, cache: URL, weightsDigest: String,
                                     contextSize: Int) throws {
        let metal = usesMetal(execution)
        guard let model = loadModel(file: file, metal: metal) else { throw Failure.modelLoad }
        defer { llama_model_free(model) }
        guard let vocabulary = llama_model_get_vocab(model) else { throw Failure.modelLoad }
        try Task.checkCancellation()
        guard let profile = try prepareProfile(input, cache: cache, weightsDigest: weightsDigest,
                                               style: style, vocabulary: vocabulary), profile.savedSize == nil else { return }
        let (context, batch) = try makeContext(model: model, metal: metal, size: contextSize)
        defer { llama_free(context) }
        defer { llama_batch_ext_free(batch) }
        try restoreProfile(profile, batch: batch, context: context, metrics: nil)
    }

    private static func makeContext(model: OpaquePointer, metal: Bool, size: Int,
                                    metrics: AssistantRunMetrics? = nil) throws -> (OpaquePointer, OpaquePointer) {
        let setup = metrics?.begin(.context)
        defer { if let setup { metrics?.end(.context, since: setup) } }
        var settings = llama_context_default_params()
        settings.n_ctx = UInt32(size)
        settings.n_batch = UInt32(batchSize)
        settings.n_ubatch = UInt32(batchSize)
        settings.n_threads = Int32(min(ProcessInfo.processInfo.activeProcessorCount, 4))
        settings.n_threads_batch = settings.n_threads
        settings.offload_kqv = metal
        settings.op_offload = metal
        guard let context = llama_init_from_model(model, settings) else { throw Failure.contextLoad }
        guard let batch = llama_batch_ext_init(context) else {
            llama_free(context)
            throw Failure.contextLoad
        }
        return (context, batch)
    }

    private static func groupSize(_ input: AssistantRankingInput, style: AssistantModelAsset.ChatStyle,
                                  vocabulary: OpaquePointer, profile: ProfileState?, contextSize: Int) throws -> Int {
        // Check real token counts before increasing a group. Keep plot excerpts in the fit test.
        let maximum = min(input.candidates.count, 128)
        guard maximum > 32 else { return 32 }
        for size in [maximum, 96, 64, 48].filter({ $0 <= maximum }) {
            var fits = true
            for start in stride(from: 0, to: input.candidates.count, by: size) {
                try Task.checkCancellation()
                let end = min(start + size, input.candidates.count)
                let group = input.replacingCandidates(with: Array(input.candidates[start..<end]))
                let tokens = try requestTokens(group, style: style, vocabulary: vocabulary, profile: profile,
                                               plot: 115, history: 36, saved: 3_000)
                if tokens.count + outputLimit > contextSize {
                    fits = false
                    break
                }
            }
            if fits { return size }
        }
        return 32
    }

    private static func fittingTokens(_ input: AssistantRankingInput, style: AssistantModelAsset.ChatStyle,
                                      vocabulary: OpaquePointer, profile: ProfileState?, contextSize: Int) throws -> [llama_token]? {
        for (description, history, saved) in [(180, 55, 6_000), (115, 36, 3_000), (65, 16, 1_200), (32, 0, 400)] {
            let tokens = try requestTokens(input, style: style, vocabulary: vocabulary, profile: profile,
                                           plot: description, history: history, saved: saved)
            if tokens.count + outputLimit <= contextSize { return tokens }
        }
        return nil
    }

    private static func packedRequest(_ input: AssistantRankingInput, layout: CandidateLayout, style: AssistantModelAsset.ChatStyle,
                                      vocabulary: OpaquePointer, profile: ProfileState?, contextSize: Int)
        throws -> (input: AssistantRankingInput, tokens: [llama_token])? {
        let prefix: [llama_token]
        if let profile {
            prefix = profile.tokens
        } else {
            let text = chatStart(style)
                + input.cachedProfilePrompt(input.profile, overviewLimit: 55, supplementalLimit: 6_000) + "\n\n"
            prefix = try tokenize(text, vocabulary: vocabulary)
        }
        let budget = min(candidateTokenBudget, contextSize - prefix.count - outputLimit)
        guard budget > 0 else { return nil }

        func encode(_ rows: ArraySlice<String>) throws -> [llama_token] {
            try Task.checkCancellation()
            let text = input.compactRequestPrompt(rows: rows) + chatEnd(style)
            return try tokenize(text, vocabulary: vocabulary, addSpecialTokens: false)
        }

        var shortestRows: [String] = []
        for limit in layout.plotLimits {
            shortestRows = input.compactCandidateRows(limit: layout.maximum, titleLimit: layout.titleLimit,
                                                      plotLimit: limit, includeSecondaryGenre: layout.includesSecondaryGenre)
            let suffix = try encode(shortestRows[...])
            if suffix.count <= budget {
                return (input.replacingCandidates(with: Array(input.candidates.prefix(shortestRows.count))), prefix + suffix)
            }
        }

        // Keep complete rows in shortlist order. A candidate number still indexes the original shortlist.
        var lower = 2
        var upper = shortestRows.count - 1
        var best: (count: Int, suffix: [llama_token])?
        while lower <= upper {
            let count = lower + (upper - lower) / 2
            let suffix = try encode(shortestRows.prefix(count))
            if suffix.count <= budget {
                best = (count, suffix)
                lower = count + 1
            } else {
                upper = count - 1
            }
        }
        guard let best else { return nil }
        return (input.replacingCandidates(with: Array(input.candidates.prefix(best.count))), prefix + best.suffix)
    }

    private static func choose(_ input: AssistantRankingInput, tokens: [llama_token], vocabulary: OpaquePointer,
                               batch: OpaquePointer, context: OpaquePointer, metrics: AssistantRunMetrics?,
                               packing: AssistantCandidatePacking, profile: ProfileState?) throws -> Int? {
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

        metrics?.pass(candidates: input.candidates.count, inputTokens: tokens.count)
        if let profile {
            try restoreProfile(profile, batch: batch, context: context, metrics: metrics)
        }
        do {
            let prefill = metrics?.begin(.prefill)
            defer { if let prefill { metrics?.end(.prefill, since: prefill) } }
            try read(tokens[(profile?.tokens.count ?? 0)...], batch: batch, context: context,
                     emitLastLogits: true, emitBatchLogits: packing == .fixedGroups, metrics: metrics)
        }
        metrics?.didReadPass()

        let generation = metrics?.begin(.generation)
        defer { if let generation { metrics?.end(.generation, since: generation) } }
        var answer = [UInt8]()
        for step in 0..<outputLimit {
            try Task.checkCancellation()
            let token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocabulary, token) { break }
            guard token >= 0 else { throw Failure.decoding }
            metrics?.generatedToken()
            var piece = [CChar](repeating: 0, count: 32)
            let length = llama_token_to_piece(vocabulary, token, &piece, 32, 0, false)
            guard length > 0 else { throw Failure.decoding }
            answer.append(contentsOf: piece.prefix(Int(length)).map(UInt8.init(bitPattern:)))
            try decode([token][...], position: tokens.count + step, batch: batch, context: context)
        }
        return input.choice(in: String(decoding: answer, as: UTF8.self))
    }

    private static func prepareProfile(_ input: AssistantRankingInput, cache: URL?, weightsDigest: String,
                                       style: AssistantModelAsset.ChatStyle, vocabulary: OpaquePointer) throws -> ProfileState? {
        guard let cache, let profile = input.profile else { return nil }
        for (history, saved) in [(55, 6_000), (36, 3_000), (16, 1_200)] {
            let text = chatStart(style) + input.cachedProfilePrompt(profile, overviewLimit: history, supplementalLimit: saved) + "\n\n"
            let tokens = try tokenize(text, vocabulary: vocabulary)
            guard tokens.count <= profileTokenLimit else { continue }
            let scope = hexDigest(Data(profile.scope.utf8))
            let tokenDigest = tokens.withUnsafeBytes { hexDigest(Data($0)) }
            let directory = cache.appendingPathComponent("profiles-v1", isDirectory: true)
                .appendingPathComponent(scope, isDirectory: true)
            let url = directory.appendingPathComponent("\(weightsDigest)-\(tokenDigest).state")
            return ProfileState(tokens: tokens, url: url)
        }
        return nil
    }

    private static func requestTokens(_ input: AssistantRankingInput, style: AssistantModelAsset.ChatStyle,
                                      vocabulary: OpaquePointer, profile: ProfileState?,
                                      plot: Int, history: Int, saved: Int) throws -> [llama_token] {
        if let profile {
            let suffix = input.requestPrompt(overviewLimit: plot) + chatEnd(style)
            return profile.tokens + (try tokenize(suffix, vocabulary: vocabulary, addSpecialTokens: false))
        }
        let text = input.prompt(overviewLimit: plot, historyOverviewLimit: history, supplementalLimit: saved)
        return try tokenize(chatStart(style) + text + chatEnd(style), vocabulary: vocabulary)
    }

    private static func restoreProfile(_ profile: ProfileState, batch: OpaquePointer,
                                       context: OpaquePointer, metrics: AssistantRunMetrics?) throws {
        try Task.checkCancellation()
        let load = metrics?.begin(.profileCache)
        let bytes = profile.restore(to: context)
        if let load { metrics?.end(.profileCache, since: load) }
        if let bytes {
            metrics?.profileCache(bytes: bytes, reusedTokens: profile.tokens.count)
            metrics?.didReadTokens(profile.tokens.count)
            return
        }

        // A failed state restore may have partially populated attention or recurrent state.
        if let memory = llama_get_memory(context) { llama_memory_clear(memory, false) }
        do {
            let prefill = metrics?.begin(.profilePrefill)
            defer { if let prefill { metrics?.end(.profilePrefill, since: prefill) } }
            try read(profile.tokens[...], batch: batch, context: context, emitLastLogits: false, metrics: metrics)
        }
        try Task.checkCancellation()
        let save = metrics?.begin(.profileCache)
        if let bytes = profile.save(from: context) { metrics?.profileCache(bytes: bytes) }
        if let save { metrics?.end(.profileCache, since: save) }
    }

    private static func read(_ tokens: ArraySlice<llama_token>, batch: OpaquePointer, context: OpaquePointer,
                             emitLastLogits: Bool, emitBatchLogits: Bool = false, metrics: AssistantRunMetrics?) throws {
        for offset in stride(from: tokens.startIndex, to: tokens.endIndex, by: batchSize) {
            let end = min(offset + batchSize, tokens.endIndex)
            try decode(tokens[offset..<end], position: offset, batch: batch, context: context,
                       emitLogits: emitBatchLogits || (emitLastLogits && end == tokens.endIndex))
            metrics?.didReadTokens(end - offset)
        }
    }

    private static func hexDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func tokenize(_ text: String, vocabulary: OpaquePointer, parseSpecialTokens: Bool = true,
                         addSpecialTokens: Bool = true) throws -> [llama_token] {
        let capacity = text.utf8.count + 8
        var tokens = [llama_token](repeating: 0, count: capacity)
        let count = llama_tokenize(vocabulary, text, Int32(text.utf8.count), &tokens, Int32(capacity), addSpecialTokens, parseSpecialTokens)
        guard count > 0 else { throw Failure.tokenization }
        return Array(tokens.prefix(Int(count)))
    }

    static func decode(_ tokens: ArraySlice<llama_token>, position: Int,
                       batch: OpaquePointer, context: OpaquePointer, checkCancellation: Bool = true,
                       emitLogits: Bool = true) throws {
        if checkCancellation { try Task.checkCancellation() }
        llama_batch_ext_clear(batch)
        for (index, token) in tokens.enumerated() {
            let batchIndex = llama_batch_ext_add_token(batch, 0, token)
            var tokenPosition = Int32(position + index)
            guard batchIndex >= 0, llama_batch_ext_set_pos(batch, batchIndex, &tokenPosition),
                  llama_batch_ext_set_output_logits(batch, batchIndex, emitLogits && index == tokens.count - 1) else {
                throw Failure.decoding
            }
        }
        guard llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else { throw Failure.decoding }
    }

    private static func chatStart(_ style: AssistantModelAsset.ChatStyle) -> String {
        switch style {
        case .qwen, .chatML: "<|im_start|>user\n"
        case .gemma: "<|turn>user\n"
        case .mistral: "[INST]"
        }
    }

    private static func chatEnd(_ style: AssistantModelAsset.ChatStyle) -> String {
        switch style {
        case .qwen:
            "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
        case .chatML:
            "<|im_end|>\n<|im_start|>assistant\n"
        case .gemma:
            "<turn|>\n<|turn>model\n"
        case .mistral:
            "[/INST]"
        }
    }

    private struct ProfileState {
        private static let maximumBytes = 192 * 1_024 * 1_024
        let tokens: [llama_token]
        let url: URL

        var savedSize: Int? {
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0, size <= Self.maximumBytes else { return nil }
            return size
        }

        func restore(to context: OpaquePointer) -> Int? {
            guard let size = savedSize else { return nil }
            var storedTokens = [llama_token](repeating: 0, count: tokens.count)
            var count = 0
            let restored = storedTokens.withUnsafeMutableBufferPointer { buffer in
                llama_state_seq_load_file(context, url.path, 0, buffer.baseAddress, buffer.count, &count)
            }
            guard restored == size, count == tokens.count, storedTokens == tokens,
                  let memory = llama_get_memory(context),
                  llama_memory_seq_pos_max(memory, 0) == llama_pos(tokens.count - 1) else { return nil }
            return restored
        }

        func save(from context: OpaquePointer) -> Int? {
            let size = llama_state_seq_get_size(context, 0)
            guard size > 0, size + tokens.count * MemoryLayout<llama_token>.size + 32 <= Self.maximumBytes else { return nil }
            let files = FileManager.default
            let directory = url.deletingLastPathComponent()
            let temporary = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("tmp")
            defer { try? files.removeItem(at: temporary) }
            do {
                try files.createDirectory(at: directory, withIntermediateDirectories: true)
                let written = tokens.withUnsafeBufferPointer { buffer in
                    llama_state_seq_save_file(context, temporary.path, 0, buffer.baseAddress, buffer.count)
                }
                guard written > 0 else { return nil }
                if files.fileExists(atPath: url.path) {
                    _ = try files.replaceItemAt(url, withItemAt: temporary)
                } else {
                    try files.moveItem(at: temporary, to: url)
                }
                // Directory listings can resolve /var to /private/var. Both paths name this file.
                for old in (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
                    where old.pathExtension == "state" && old.lastPathComponent != url.lastPathComponent {
                    try? files.removeItem(at: old)
                }
                return written
            } catch {
                return nil
            }
        }
    }

    private enum Failure: Error {
        case modelLoad, contextLoad, tokenization, decoding
    }
}

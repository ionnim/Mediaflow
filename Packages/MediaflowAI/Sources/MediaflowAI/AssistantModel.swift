import Foundation

public enum AssistantModel: String, CaseIterable, Codable, Identifiable, Sendable {
    case qwen, vikhr, empero, bonsai, gemmaLite, gemmaLiteLegacy, gemmaGGUF, ministral, embedding, harrier

    // Keep retired IDs decodable so earlier downloads can still be removed in Storage.
    public static let recommendationModels: [Self] = [.qwen, .bonsai, .gemmaLite, .ministral]

    public var id: String { rawValue }

    public var hasRuntime: Bool {
        switch asset.backend {
        case .llama, .libraryIndex:
            #if canImport(llama)
            true
            #else
            false
            #endif
        case .liteRT, .embedding:
            #if canImport(CLiteRTLM)
            true
            #else
            false
            #endif
        }
    }

    public var supportsProfileCache: Bool {
        if case .llama = asset.backend { return true }
        return false
    }

    public var asset: AssistantModelAsset {
        switch self {
        case .qwen:
            .init(name: "Qwen3.5-2B", format: "Q5_K_M", backend: .llama(.qwen),
                  repository: "unsloth/Qwen3.5-2B-GGUF", filename: "Qwen3.5-2B-Q5_K_M.gguf",
                  revision: "f6d5376be1edb4d416d56da11e5397a961aca8ae", bytes: 1_435_238_656,
                  sha256: "1885b3a9195f8cc09da9a7a7a75afdc1e8d5cbf9fc4a499c3961dddea37098ac")
        case .vikhr:
            .init(name: "Vikhr-Qwen-2.5-1.5B-Instruct", format: "Q5_K_M", backend: .llama(.chatML),
                  repository: "Vikhrmodels/Vikhr-Qwen-2.5-1.5B-Instruct-GGUF", filename: "Vikhr-Qwen-2.5-1.5b-Instruct-Q5_K_M.gguf",
                  revision: "f3d0a36f09a910b9f50ae1bf388d147aca0b75d4", bytes: 1_124_702_848,
                  sha256: "52d7e58307cb9192fb084773f303cf03db5335cba187535144735746c96b237f")
        case .empero:
            .init(name: "Empero Qwen3.8-2B-Distill", format: "Q4_K_M", backend: .llama(.qwen),
                  repository: "empero-ai/Qwen3.8-2B-Distill-GGUF", filename: "Qwen3.8-2B-Q4_K_M.gguf",
                  revision: "f4f73582d0b149595450c719b9a7521a03894f9c", bytes: 1_312_164_224,
                  sha256: "4aa0fb13c431514262f259d420ecc95a8714df58ac2a2384514e20b93983f0ff")
        case .bonsai:
            .init(name: "Ternary Bonsai 2 4B", format: "Q2_0", backend: .llama(.qwen),
                  repository: "prism-ml/Ternary-Bonsai-2-4B-gguf", filename: "Ternary-Bonsai-2-4B-Q2_0.gguf",
                  revision: "50ebba61be85e5be07e8083db468ace0fc1bac43", bytes: 1_212_103_520,
                  sha256: "64a5183b44921bdb5ac4a6f5f92007821d6ebe5c66997d3c147fd214ab9433d4")
        case .gemmaLite:
            .init(name: "Gemma 4 E2B-it", format: "LiteRT-LM", backend: .liteRT,
                  repository: "litert-community/gemma-4-E2B-it-litert-lm", filename: "gemma-4-E2B-it.litertlm",
                  revision: "c6a1202a829ddd234650c1adaebfa7215c935c8b", bytes: 2_481_831_936,
                  sha256: "3bbd6af6e175fec302cf1a0ebbbf13a0dd15a446215e20abec980042d9f27415")
        case .gemmaLiteLegacy:
            .init(name: "Gemma 4 E2B-it", format: "LiteRT-LM · 2.59 GB", backend: .liteRT,
                  repository: "litert-community/gemma-4-E2B-it-litert-lm", filename: "gemma-4-E2B-it.litertlm",
                  revision: "2e12bfd869b2962984f97a1f2a26807316d534cc", bytes: 2_588_147_712,
                  sha256: "181938105e0eefd105961417e8da75903eacda102c4fce9ce90f50b97139a63c")
        case .gemmaGGUF:
            .init(name: "Gemma 4 E2B-it", format: "GGUF · QAT Q4_0", backend: .llama(.gemma),
                  repository: "google/gemma-4-E2B-it-qat-q4_0-gguf", filename: "gemma-4-E2B_q4_0-it.gguf",
                  revision: "675cff42a74c774d6cb76f76d8eacb49b48c9b93", bytes: 3_349_516_256,
                  sha256: "fa401b55b07ee70a54c6dae3903c783a6e65064312529ea57175cb5f8dec6634")
        case .ministral:
            .init(name: "Ministral 3 3B Instruct", format: "Q4_K_M", backend: .llama(.mistral),
                  repository: "mistralai/Ministral-3-3B-Instruct-2512-GGUF", filename: "Ministral-3-3B-Instruct-2512-Q4_K_M.gguf",
                  revision: "eb599d408350ea2bb60452cb86be7c7b2fc28227", bytes: 2_147_023_008,
                  sha256: "9ed150d4367e68df0ac8e1540f6ddc65b42d0ee26378329d1ecbca60f93fc5f8")
        case .embedding:
            .init(name: "EmbeddingGemma 2 Text", format: "INT4", backend: .embedding,
                  repository: "litert-community/embeddinggemma-2-text-270m-litert-lm", filename: "embeddinggemma-2-text-270m.litertlm",
                  revision: "9be6e8b90982095dc05c2bd162e4b954ee4dbac7", bytes: 164_626_432,
                  sha256: "2d079ee2f6f066b1f368e8d7c819f55214eaef1d0513b312321901f30ab286fb")
        case .harrier:
            .init(name: "Microsoft Harrier 0.6B", format: "GGUF · F16", backend: .libraryIndex,
                  repository: "mradermacher/harrier-oss-v1-0.6b-GGUF", filename: "harrier-oss-v1-0.6b.f16.gguf",
                  revision: "d79decec1ab9442e969e79804515b9c31683d30e", bytes: 1_198_183_680,
                  sha256: "f3af313d8f58b59f282bdf7299a6ad738efdcb0644e7a98ee6deb106336e717a")
        }
    }
}

public struct AssistantModelAsset: Sendable {
    enum Backend: Sendable {
        case llama(ChatStyle)
        case liteRT
        case embedding
        case libraryIndex
    }

    enum ChatStyle: Sendable {
        case qwen, chatML, gemma, mistral
    }

    public let name: String
    public let format: String
    let backend: Backend
    private let repository: String
    public let filename: String
    public let revision: String
    public let bytes: Int64
    public let sha256: String

    public var sourceURL: URL { URL(string: "https://huggingface.co/\(repository)")! }
    public var downloadURL: URL {
        sourceURL.appendingPathComponent("resolve").appendingPathComponent(revision).appendingPathComponent(filename)
    }

    init(name: String, format: String, backend: Backend, repository: String, filename: String,
         revision: String, bytes: Int64, sha256: String) {
        self.name = name
        self.format = format
        self.backend = backend
        self.repository = repository
        self.filename = filename
        self.revision = revision
        self.bytes = bytes
        self.sha256 = sha256
    }
}

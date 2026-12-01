import Foundation

nonisolated enum MinutesProvider: String, CaseIterable, Codable, Identifiable, Sendable {
    case deepseek, openai, openrouter
    var id: String { rawValue }
    var displayName: String {
        switch self { case .deepseek: return "DeepSeek"; case .openai: return "OpenAI"; case .openrouter: return "OpenRouter" }
    }
    var keyEnvironmentVariable: String {
        switch self { case .deepseek: return "DEEPSEEK_API_KEY"; case .openai: return "OPENAI_API_KEY"; case .openrouter: return "OPENROUTER_API_KEY" }
    }
    var endpoint: URL {
        switch self {
        case .deepseek: return URL(string: "https://api.deepseek.com/chat/completions")!
        case .openai: return URL(string: "https://api.openai.com/v1/responses")!
        case .openrouter: return URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        }
    }
    // Cap each request below the documented context window; UTF-8 bytes bound byte-level BPE tokens.
    var models: [MinutesModel] {
        switch self {
        case .deepseek:
            // Documented: 1M context, 384K max output. Bytes >= tokens, so 600 KB + 32K output stays well inside 1M.
            return [MinutesModel(id: "deepseek-flash", displayName: "DeepSeek Flash", inputByteLimit: 600_000, outputTokens: 32_768)]
        case .openai:
            return [MinutesModel(id: "gpt-5.6-sol", displayName: "GPT-5.6 Sol", inputByteLimit: 60_000, outputTokens: 16_384)]
        case .openrouter:
            return [MinutesModel(id: "openai/gpt-4o-mini", displayName: "GPT-4o mini · OpenRouter", inputByteLimit: 60_000, outputTokens: 8_192)]
        }
    }
}

nonisolated struct MinutesModel: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let inputByteLimit: Int
    let outputTokens: Int
    let capabilityVersion = "2026-11-15"
}

nonisolated struct MinutesSelection: Codable, Equatable, Sendable {
    var provider: MinutesProvider
    var modelID: String
    init(provider: MinutesProvider = .deepseek, modelID: String? = nil) {
        self.provider = provider
        self.modelID = modelID ?? provider.models[0].id
    }
    var model: MinutesModel? { provider.models.first { $0.id == modelID } }
    func validate() throws {
        guard model != nil else { throw MinutesError.invalidInput("模型不受支持或已下线，请更新应用或选择其他服务。") }
    }
}

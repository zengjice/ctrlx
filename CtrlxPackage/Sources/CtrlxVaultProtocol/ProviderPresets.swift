import Foundation

/// Built-in custom API Provider templates for quick one-step setup in
/// `AgentProviderEditorSheet`.
public struct VaultProviderPreset: Sendable, Identifiable, Equatable {
    public let id: String
    public let pluginID: String
    public let displayName: String
    public let defaultName: String
    public let baseURL: String
    public let defaultModel: String
    public let additionalModels: [String]
    public let authHeader: VaultAuthHeader
    public let environmentKey: String
    public let isLoopbackDirect: Bool

    public init(
        id: String,
        pluginID: String,
        displayName: String,
        defaultName: String,
        baseURL: String,
        defaultModel: String,
        additionalModels: [String] = [],
        authHeader: VaultAuthHeader,
        environmentKey: String,
        isLoopbackDirect: Bool = false
    ) {
        self.id = id
        self.pluginID = pluginID
        self.displayName = displayName
        self.defaultName = defaultName
        self.baseURL = baseURL
        self.defaultModel = defaultModel
        self.additionalModels = additionalModels
        self.authHeader = authHeader
        self.environmentKey = environmentKey
        self.isLoopbackDirect = isLoopbackDirect
    }

    public static func presets(for pluginID: String) -> [VaultProviderPreset] {
        switch pluginID {
        case ManagedAccountPlugin.codex.pluginID:
            [
                VaultProviderPreset(
                    id: "codex-openrouter",
                    pluginID: "codex",
                    displayName: "OpenRouter",
                    defaultName: "OpenRouter",
                    baseURL: "https://openrouter.ai/api/v1",
                    defaultModel: "openai/gpt-5.4",
                    additionalModels: ["anthropic/claude-sonnet-4.6", "google/gemini-2.5-pro"],
                    authHeader: .authorizationBearer,
                    environmentKey: "OPENROUTER_API_KEY"
                ),
                VaultProviderPreset(
                    id: "codex-openai-api",
                    pluginID: "codex",
                    displayName: "OpenAI API",
                    defaultName: "OpenAI API",
                    baseURL: "https://api.openai.com/v1",
                    defaultModel: "gpt-5.4",
                    additionalModels: ["gpt-5.4-mini"],
                    authHeader: .authorizationBearer,
                    environmentKey: "OPENAI_API_KEY"
                ),
                VaultProviderPreset(
                    id: "codex-deepseek",
                    pluginID: "codex",
                    displayName: "DeepSeek",
                    defaultName: "DeepSeek",
                    baseURL: "https://api.deepseek.com/v1",
                    defaultModel: "deepseek-reasoner",
                    additionalModels: ["deepseek-chat"],
                    authHeader: .authorizationBearer,
                    environmentKey: "DEEPSEEK_API_KEY"
                ),
                VaultProviderPreset(
                    id: "codex-ollama",
                    pluginID: "codex",
                    displayName: "Local Ollama (Direct)",
                    defaultName: "Ollama Local",
                    baseURL: "http://127.0.0.1:11434/v1",
                    defaultModel: "qwen3-coder",
                    additionalModels: [],
                    authHeader: .authorizationBearer,
                    environmentKey: "OLLAMA_API_KEY",
                    isLoopbackDirect: true
                ),
            ]
        case ManagedAccountPlugin.claudeCode.pluginID:
            [
                VaultProviderPreset(
                    id: "claude-anthropic-api",
                    pluginID: "claude-code",
                    displayName: "Anthropic API",
                    defaultName: "Anthropic API",
                    baseURL: "https://api.anthropic.com",
                    defaultModel: "claude-sonnet-4-6",
                    additionalModels: ["claude-opus-4-6", "claude-haiku-4-5"],
                    authHeader: .xAPIKey,
                    environmentKey: "ANTHROPIC_API_KEY"
                ),
                VaultProviderPreset(
                    id: "claude-openrouter",
                    pluginID: "claude-code",
                    displayName: "OpenRouter (Anthropic)",
                    defaultName: "OpenRouter",
                    baseURL: "https://openrouter.ai/api",
                    defaultModel: "anthropic/claude-sonnet-4.6",
                    additionalModels: ["anthropic/claude-opus-4.6"],
                    authHeader: .anthropicAuthToken,
                    environmentKey: "ANTHROPIC_AUTH_TOKEN"
                ),
                VaultProviderPreset(
                    id: "claude-deepseek",
                    pluginID: "claude-code",
                    displayName: "DeepSeek (Anthropic)",
                    defaultName: "DeepSeek",
                    baseURL: "https://api.deepseek.com/anthropic",
                    defaultModel: "deepseek-chat",
                    additionalModels: ["deepseek-reasoner"],
                    authHeader: .anthropicAuthToken,
                    environmentKey: "ANTHROPIC_AUTH_TOKEN"
                ),
                VaultProviderPreset(
                    id: "claude-ollama",
                    pluginID: "claude-code",
                    displayName: "Local Ollama (Direct)",
                    defaultName: "Ollama Local",
                    baseURL: "http://127.0.0.1:11434",
                    defaultModel: "qwen3-coder",
                    additionalModels: [],
                    authHeader: .anthropicAuthToken,
                    environmentKey: "ANTHROPIC_AUTH_TOKEN",
                    isLoopbackDirect: true
                ),
            ]
        case ManagedAccountPlugin.antigravity.pluginID:
            [
                VaultProviderPreset(
                    id: "antigravity-gemini-api",
                    pluginID: "antigravity",
                    displayName: "Gemini API (Official)",
                    defaultName: "Gemini API",
                    baseURL: ManagedAccountPlugin.antigravityOfficialGeminiBaseURL,
                    defaultModel: "gemini-3.1-pro-low",
                    additionalModels: ["gemini-3.1-pro-high", "gemini-4-neon-medium", "gemini-4-carbon-medium"],
                    authHeader: .xGoogAPIKey,
                    environmentKey: "GEMINI_API_KEY"
                ),
                VaultProviderPreset(
                    id: "antigravity-gemini-gateway",
                    pluginID: "antigravity",
                    displayName: "Custom Gemini Gateway (HTTPS)",
                    defaultName: "Gemini Gateway",
                    baseURL: "https://api.example.com",
                    defaultModel: "gemini-3.1-pro-low",
                    additionalModels: [],
                    authHeader: .xGoogAPIKey,
                    environmentKey: "GEMINI_API_KEY"
                ),
                VaultProviderPreset(
                    id: "antigravity-loopback",
                    pluginID: "antigravity",
                    displayName: "Local Gemini Proxy (Direct)",
                    defaultName: "Local Gemini Proxy",
                    baseURL: "http://127.0.0.1:8080",
                    defaultModel: "gemini-3.1-pro-low",
                    additionalModels: [],
                    authHeader: .xGoogAPIKey,
                    environmentKey: "GEMINI_API_KEY",
                    isLoopbackDirect: true
                ),
            ]
        default:
            []
        }
    }
}

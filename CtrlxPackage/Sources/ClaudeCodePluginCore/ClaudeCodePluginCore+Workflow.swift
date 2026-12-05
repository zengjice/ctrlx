import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol

extension ClaudeCodePluginCore: AgentWorkflowProviding, AgentSessionRenaming {
    public nonisolated var sessionRenameCommand: AgentSessionRenameCommand {
        .inline("/rename")
    }

    public nonisolated var workflowCLIVersionSupport: String? {
        AgentCLIVersionPolicy.claudeCode.supportedVersions
    }

    public nonisolated func supportsWorkflowCLI(_ version: String) -> Bool {
        AgentCLIVersionPolicy.claudeCode.supports(version)
    }

    public nonisolated var workflowComposer: AgentWorkflowComposer {
        .init(prompt: "❯ ", enclosedByRules: true, drawsInverseCursor: true, allowsTitleInTopRule: true)
    }

    public nonisolated var workflowCapabilities: AgentWorkflowCapabilities {
        .init(maximumInputBytes: 256 * 1_024, mediaTypes: ["image/png", "image/jpeg"])
    }

    public nonisolated func workflowTranscript(conversationID: String, nativeTurnID: String, prompt: String, candidate: String) -> any AgentWorkflowTranscriptParser {
        ClaudeWorkflowTranscript(conversationID: conversationID, nativeTurnID: nativeTurnID, prompt: prompt, candidate: candidate)
    }
}

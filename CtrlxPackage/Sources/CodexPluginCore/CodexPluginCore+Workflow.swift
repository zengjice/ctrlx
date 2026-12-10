import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

extension CodexPluginCore: AgentWorkflowProviding, AgentSessionRenaming {
    public nonisolated var sessionRenameCommand: AgentSessionRenameCommand {
        .inline("/rename")
    }

    public nonisolated var workflowCLIVersionSupport: String? {
        distribution.automationVersionPolicy.supportedVersions
    }

    public nonisolated func supportsWorkflowCLI(_ version: String) -> Bool {
        distribution.automationVersionPolicy.supports(version)
    }

    public nonisolated var workflowComposer: AgentWorkflowComposer {
        .init(prompt: distribution == .codex ? "› " : "❯ ", dimPlaceholder: distribution == .codex ? "Ask Codex to do anything" : "Ask TRAE CLI to do anything", allowsAnyDimPlaceholder: distribution == .traex, pendingInputHints: ["Queued follow-up inputs"])
    }

    public nonisolated var workflowCapabilities: AgentWorkflowCapabilities {
        .init(maximumInputBytes: 256 * 1_024, mediaTypes: ["image/png", "image/jpeg"])
    }

    public nonisolated func isSkippableStartupUpdate(_ lines: [String]) -> Bool {
        guard distribution == .codex else { return false }
        // Codex 0.160–0.175 update_prompt.rs: Escape selects NotNow, without
        // changing the saved dismissal version or selecting the default updater.
        let text = lines.map { line in
            let value = line.trimmingCharacters(in: .whitespaces)
            return value.hasPrefix("› ") ? String(value.dropFirst(2)) : value
        }.joined().filter { !$0.isWhitespace }
        return text.wholeMatch(of: /Updateavailable·[0-9]+\.[0-9]+\.[0-9]+→[0-9]+\.[0-9]+\.[0-9]+Releasenotes:https:\/\/github\.com\/openai\/codex\/releases\/latest1\.Updatenow\(runs`[^`]+`\)2\.Skip3\.Skipuntilnextversionentercontinue·escskip/) != nil
    }

    public nonisolated func workflowTranscript(conversationID: String, nativeTurnID: String, prompt: String, candidate: String) -> any AgentWorkflowTranscriptParser {
        CodexWorkflowTranscript(conversationID: conversationID, nativeTurnID: nativeTurnID, agentName: distribution.displayName)
    }
}

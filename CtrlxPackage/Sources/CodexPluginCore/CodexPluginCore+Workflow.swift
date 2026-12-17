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

extension CodexPluginCore: AgentStartupFolderTrustProviding {
    public nonisolated func promptAction(in lines: [String], directory: String) -> AgentPromptAction? {
        if isSkippableStartupUpdate(lines) {
            return .skipUpdate
        }
        if isStartupFolderTrust(lines, directory: directory) {
            return .trustFolder
        }
        return nil
    }

    public nonisolated func isStartupFolderTrust(_ lines: [String], directory: String) -> Bool {
        guard distribution == .codex, directory.hasPrefix("/") else { return false }
        // Unlike an update, Enter persists a decision. Keep the path and selection
        // exact, allowing the warning to wrap only between words.
        let rows = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard
            rows.count >= 6, rows[0] == "Folder access", rows[1].utf8.elementsEqual(directory.utf8),
            let selection = rows.firstIndex(of: "› 1. Trust and continue"), selection > 2 else { return false }
        return rows[2..<selection].joined(separator: " ") ==
            "Trust this folder? Codex can read, edit, and run files here, subject to your permission settings. Folder settings can run code automatically, even without a model request. Continue only if you trust these files. Your trust decision will be saved."
            && rows[(selection + 1)...].joined(separator: " ") == "2. Back to Agent Command Center enter continue · esc back · ⌃c quit"
    }

    public nonisolated func isFolderTrustResume(_ invocation: AgentResumeInvocation, conversationID: String, directory: String) -> Bool {
        // The Host removes only a verified local native Chat socket from argv.
        guard
            distribution == .codex, UUID(uuidString: conversationID) != nil,
            invocation.arguments.starts(with: ["resume", conversationID, "-C", directory]) else { return false }
        return !invocation.arguments.dropFirst(4).contains {
            $0.hasPrefix("-C") || $0 == "--cd" || $0.hasPrefix("--cd=") || $0 == "--remote" || $0.hasPrefix("--remote=")
        }
    }
}

import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

extension CodexPluginCore: AgentHookTrustProviding {
    /// Only the untouched startup menu, including its default selection and skip footer.
    public nonisolated static func isStartupHookReview(lines: [String]) -> Bool {
        let text = lines.flatMap { $0.split(whereSeparator: \.isWhitespace) }.joined(separator: " ")
        return text.wholeMatch(of: /Hooks need review (?:1 hook is|[1-9][0-9]* hooks are) new or changed\. Hooks can run outside the sandbox after you trust them\. › 1\. Review hooks 2\. Trust all and continue 3\. Continue without trusting \(hooks won't run\) enter confirm · esc skip/) != nil
    }

    public nonisolated var hookTrustComposer: AgentWorkflowComposer {
        workflowComposer
    }

    public nonisolated func hookTrustPanel(lines: [String]) -> AgentHookTrustPanel? {
        let rows = lines.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.filter { !$0.isEmpty }
        guard
            let title = rows.lastIndex(of: "Hooks"),
            let table = rows.indices.dropFirst(title + 1).first(where: {
                rows[$0].hasPrefix("Event Installed Active ") || rows[$0] == "Event Active/Installed"
            }),
            rows[(title + 1)..<table].joined(separator: " ").hasPrefix("Lifecycle hooks from config and enabled plugins."),
            !rows.dropFirst(title + 1).contains("Issues"),
            let footer = rows.last else { return nil }
        switch footer {
        case "t trust all · enter review · esc close": return .needsReview
        case "enter details · esc close": return .trusted
        default: return nil
        }
    }

    public func trustHooks(terminal: AgentHookTrustTerminal, refreshIfTrusted: Bool = false) async throws -> AgentHookTrustResult {
        guard distribution == .codex else {
            throw AgentHookTrustError("Manage Traex hook approval and refresh with /hooks in its terminal.")
        }
        try await terminal.perform(.open)
        let panel = try await waitForHookTrustPanel(terminal)
        if panel == .needsReview {
            try await terminal.perform(.trustAll)
            // The first repaint is optimistic. Reopen to verify persisted trust
            // through Codex's own hooks/list request before reporting success.
            _ = try await waitForHookTrustPanel(terminal, expected: .trusted)
            try await terminal.perform(.close)
            try await terminal.perform(.open)
            guard try await waitForHookTrustPanel(terminal) == .trusted else {
                throw AgentHookTrustError("Codex still reports hooks requiring review. Check /hooks before trying again.")
            }
        } else if refreshIfTrusted {
            try await refreshTrustedHooks(terminal)
        }
        try await terminal.perform(.close)
        // Approval and runtime refresh are reported separately on the wire.
        return panel == .needsReview ? .approved : .alreadyTrusted
    }

    private func waitForHookTrustPanel(_ terminal: AgentHookTrustTerminal, expected: AgentHookTrustPanel? = nil) async throws -> AgentHookTrustPanel {
        var previous: AgentHookTrustPanel?
        var stableReads = 0
        for _ in 0..<30 {
            try Task.checkCancellation()
            let panel = try hookTrustPanel(lines: await terminal.read())
            if let panel, expected == nil || panel == expected {
                stableReads = previous == panel ? stableReads + 1 : 1
                // Let Codex finish its rapid-paste window before the next key.
                if stableReads >= 4 {
                    return panel
                }
            } else {
                stableReads = 0
            }
            previous = panel
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AgentHookTrustError("Codex did not show the expected /hooks controls. Check its terminal; no automatic retry was performed.")
    }
}

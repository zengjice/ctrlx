@testable import CtrlxCore
import AntigravityPluginCore
import CodexPluginCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentPromptMonitorTests {
    private let update = """
    Update available · 0.175.0 → 0.176.0
    Release notes: https://github.com/openai/codex/releases/latest
    › 1. Update now (runs `npm install -g @openai/codex`)
    2. Skip
    3. Skip until next version
    enter continue · esc skip
    """
    private let survey = """
    Error ID: 01234567-89ab-4cde-8fab-0123456789ab-1390
    How's the CLI experience so far? Help us improve:
    [1] Good [2] Fine [3] Bad [0] Skip
    ? for shortcuts
    """

    @Test(arguments: ["new", "manual", "both", "old-process", "wrong-plugin", "stale", "discovery", "screen", "process", "human", "occupied", "directory", "workspace", "lost-write", "folder", "unknown", "unsupported", "feedback"])
    func onlyTheRequestedLaunchReceivesOneAllowedKey(_ scenario: String) async {
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%1")
        let pluginID = scenario == "feedback" ? "antigravity" : "codex"
        let core: any AgentPromptProviding = scenario == "feedback" ? AntigravityPluginCore(sidecar: EchoPluginCore()) : PromptOnlyCore()
        var captures = 0, writes = 0, failures = 0
        let monitor = AgentPromptMonitor(
            hostID: UUID(), gate: gate, timeout: .milliseconds(250), pollInterval: .milliseconds(1),
            provider: { _ in scenario == "unsupported" ? nil : core },
            capture: { _ in
                captures += 1
                if scenario == "discovery", captures == 1 {
                    throw AgentWorkflowInspectionUnavailable()
                }
                let changed = captures > 1
                let liveWorkspace = scenario == "workspace" ? WorkspacePaneIdentity(serverID: "other", sessionID: UUID(), windowID: UUID(), paneID: UUID()) : workspace
                let binding = try #require(AgentProcessBinding(
                    paneID: "%1", workspacePane: liveWorkspace,
                    detected: .init(path: "/project", pluginID: pluginID, processIDs: ["42"]),
                    runtimeID: { _ in scenario == "process" && changed ? "other" : "new" }
                ))
                let menu: String
                switch scenario {
                case "feedback": menu = survey
                case "both" where writes > 0: menu = survey
                case "folder": menu = "folder"
                case "unknown": menu = "Please log in"
                case "screen" where changed: menu = "Please log in"
                default: menu = update
                }
                if scenario == "human", changed {
                    _ = gate.admitEdit(paneID: "%1")
                }
                return .init(
                    binding: binding, directory: scenario == "directory" ? "/other" : "/project",
                    terminal: .init(ansi: menu + String(repeating: "\n", count: 12), width: 100, height: 12, cursorX: 0, cursorY: 0, cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex")
                )
            }, validate: { _ in
                if scenario == "occupied" {
                    throw AgentRestartError("A message is pending")
                }
            }, send: { action, snapshot, inputClaim, checkWrite in
                #expect(action == (scenario == "feedback" || (scenario == "both" && writes > 0) ? .skipFeedback : .skipUpdate))
                let commands = try action.commands(paneID: "%1", capture: snapshot.terminal)
                #expect(commands.count == 1)
                #expect(commands[0].joined().contains(action == .skipFeedback ? "'0'" : "'Escape'"))
                try gate.perform(inputClaim) { try checkWrite()
                    writes += 1
                }
                if scenario == "lost-write" {
                    throw AgentRestartError("Unknown write result")
                }
            }, onFailure: { _ in failures += 1 }
        )
        monitor.start(workspace: workspace, directory: "/project", claim: claim, previousRuntime: scenario == "manual" ? "old" : scenario == "old-process" ? "new" : nil, pluginID: scenario == "wrong-plugin" ? "claude-code" : nil)
        await monitor.wait(paneID: "%1")
        #expect(writes == (scenario == "both" ? 2 : ["new", "manual", "stale", "discovery", "feedback", "lost-write"].contains(scenario) ? 1 : 0))
        #expect(failures == (["human", "occupied", "lost-write"].contains(scenario) ? 1 : 0))
        await monitor.shutdown()
    }

    @Test
    func shutdownStopsWaitingBeforeAnyPromptCanBeHandled() async {
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let gate = AgentWorkflowInputGate()
        var writes = 0
        let monitor = AgentPromptMonitor(
            hostID: UUID(), gate: gate, provider: { _ in PromptOnlyCore() },
            capture: { _ in nil }, validate: { _ in }, send: { _, _, _, _ in writes += 1 }, onFailure: { _ in Issue.record("Unexpected failure") }
        )
        monitor.start(workspace: workspace, directory: "/project", claim: gate.claim(paneID: "%1"))
        await monitor.shutdown()
        #expect(writes == 0)
    }
}

/// Menu recognition is usable without a workflow or message provider.
private actor PromptOnlyCore: AgentPromptProviding {
    nonisolated func promptAction(in lines: [String], directory: String) -> AgentPromptAction? {
        if AntigravityPluginCore(sidecar: EchoPluginCore()).isSkippableRetryFeedback(lines) {
            return .skipFeedback
        }
        if lines.first == "folder" {
            return .trustFolder
        }
        return CodexPluginCore().promptAction(in: lines, directory: directory)
    }
}

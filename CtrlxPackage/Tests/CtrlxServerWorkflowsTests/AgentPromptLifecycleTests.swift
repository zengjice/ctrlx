import AntigravityPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentPromptLifecycleTests {
    private let core = AntigravityPluginCore(sidecar: EchoPluginCore())
    private let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())

    private func snapshot(_ kind: String) throws -> AgentPromptAction.Snapshot {
        let rule = String(repeating: "─", count: 100)
        let ansi = switch kind {
        case "ready": "\(rule)\n> \n\(rule)\n? for shortcuts"
        case "draft": "\(rule)\n> saved text\n\(rule)\n? for shortcuts"
        case "menu": "Error ID: 01234567-89ab-4cde-8fab-0123456789ab-1390\nHow's the CLI experience so far? Help us improve:\n[1] Good [2] Fine [3] Bad [0] Skip\n? for shortcuts"
        default: "Starting"
        }
        let composer = kind == "ready" || kind == "draft"
        return try .init(
            binding: #require(AgentProcessBinding(
                paneID: "%1", workspacePane: workspace,
                detected: .init(path: "/project", pluginID: "antigravity", processIDs: ["42"]),
                runtimeID: { _ in "runtime" }
            )),
            directory: "/project",
            terminal: .init(ansi: ansi + String(repeating: "\n", count: 12), width: 100, height: 12, cursorX: composer ? 2 : 0, cursorY: 1, cursorVisible: composer, bracketedPaste: true, inCopyMode: false, foregroundCommand: "agy")
        )
    }

    @Test(arguments: ["ready", "draft", "queued-ready", "loading-ready", "ordinary-message"])
    func seeingAnInputPhaseEndsTheLaunchWatch(_ scenario: String) async {
        let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%1")
        var reads = 0
        let writes = LockIsolated(0), messages = LockIsolated(0)
        let instance = AgentWorkflowInstance(
            hostID: UUID(), pluginID: "antigravity", processID: 42, processRuntimeID: "runtime",
            workspacePane: workspace, paneID: "%1", conversationID: UUID().uuidString,
            displayName: "agy", workingDirectory: "/project", capabilities: core.workflowCapabilities, readiness: .ready
        )
        let writer = AgentInputWriter(gate: gate, inspect: { $0 }, submit: { _, _, _, launch, _ in try launch { messages.withValue { $0 += 1 } } })
        let monitor = AgentPromptMonitor(
            hostID: instance.hostID, gate: gate, timeout: .milliseconds(250), pollInterval: .milliseconds(1),
            provider: { _ in core }, capture: { _ in
                reads += 1
                let kind: String
                switch (scenario, reads) {
                case ("ready", 1): kind = "ready"
                case ("draft", 1): kind = "draft"
                case ("queued-ready", 1): kind = "menu"
                case ("loading-ready", 1),
                     ("ordinary-message", 1): kind = "loading"
                case ("queued-ready", 2),
                     ("loading-ready", 2),
                     ("ordinary-message", 2): kind = "ready"
                default: kind = "menu"
                }
                if scenario == "ordinary-message", kind == "ready" {
                    try await writer.write(
                        instance: instance, file: URL(fileURLWithPath: "/dev/null"), images: [], claim: gate.claim(paneID: "%1"),
                        authorize: { AgentWorkflowWriteAuthorization(expiresAt: .now.addingTimeInterval(10)) }
                    )
                }
                return try snapshot(kind)
            }, validate: { _ in }, send: { _, _, _, checkWrite in
                try checkWrite()
                writes.withValue { $0 += 1 }
            }, onFailure: { error in Issue.record("Unexpected failure: \(error)") }
        )
        monitor.start(workspace: workspace, directory: "/project", claim: claim)
        await monitor.wait(paneID: "%1")
        #expect(reads == (["ready", "draft"].contains(scenario) ? 1 : 2))
        #expect(messages.value == (scenario == "ordinary-message" ? 1 : 0))
        #expect(writes.value == 0)
        await monitor.shutdown()
    }

    @Test(arguments: ["capture", "queue", "validate", "dispatch", "timely"])
    func expiryPreventsKeysAtEverySuspension(_ scenario: String) async throws {
        let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%1")
        let delay = Duration.milliseconds(400)
        let writes = LockIsolated(0)
        let (started, entered) = AsyncStream.makeStream(of: Void.self)
        let blocker: Task<Void, Error>?
        if scenario == "queue" {
            blocker = Task {
                try await gate.workflow(claim) {
                    entered.yield()
                    entered.finish()
                    try await Task.sleep(for: delay)
                }
            }
            for await _ in started {
                break
            }
        } else {
            blocker = nil
        }
        let monitor = AgentPromptMonitor(
            hostID: UUID(), gate: gate, timeout: .milliseconds(250), pollInterval: .milliseconds(1),
            provider: { _ in core }, capture: { _ in
                if scenario == "capture" {
                    try await Task.sleep(for: delay)
                }
                return try snapshot("menu")
            }, validate: { _ in
                if scenario == "validate" {
                    try await Task.sleep(for: delay)
                }
            }, send: { action, screen, inputClaim, checkWrite in
                try await withDependencies {
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
                    $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                        if scenario == "dispatch" {
                            try await Task.sleep(for: delay)
                        }
                        try await launch { writes.withValue { $0 += 1 } }
                        return .init(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                } operation: {
                    try await action.send(screen, tmuxService: TmuxService(), gate: gate, claim: inputClaim, checkWrite: checkWrite)
                }
            }, onFailure: { error in Issue.record("Unexpected failure: \(error)") }
        )
        monitor.start(workspace: workspace, directory: "/project", claim: claim)
        await monitor.wait(paneID: "%1")
        try await blocker?.value
        #expect(writes.value == (scenario == "timely" ? 1 : 0))
        await monitor.shutdown()
    }
}

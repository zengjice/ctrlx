import ConcurrencyExtras
import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
struct AgentChatNavigationTests {
    @MainActor
    final class Barrier {
        var entered = false
        var resume: CheckedContinuation<Void, Never>?
        func wait() async {
            entered = true
            await withCheckedContinuation { resume = $0 }
        }

        func release() {
            resume?.resume()
            resume = nil
        }
    }

    private func instance(runtime: String = "runtime", conversation: String = "native", workspace: WorkspacePaneIdentity? = nil, host: UUID = UUID()) -> AgentWorkflowInstance {
        .init(
            hostID: host,
            pluginID: "codex",
            processID: 42,
            processRuntimeID: runtime,
            workspacePane: workspace ?? .init(serverID: "123:456", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: conversation,
            displayName: "test",
            workingDirectory: "/repo",
            capabilities: nil,
            readiness: .ready
        )
    }

    @Test(arguments: ["normal", "process", "conversation", "workflow-active", "workflow-queued", "workflow-launch"])
    func queuedNavigationChecksRecipientAndOwnership(phase: String) async throws {
        let expected = instance(), gate = AgentWorkflowInputGate(), barrier = Barrier()
        var current = expected
        let writes = LockIsolated(0)
        let launches = LockIsolated(0)
        try await withDependencies {
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                let firstLaunch = launches.withValue { count in count += 1
                    return count == 1
                }
                if phase == "workflow-launch", firstLaunch {
                    gate.reserveWorkflowAgents([expected.agentID])
                }
                try await launch { writes.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let tmux = TmuxService(tmuxPath: "/test/tmux", socketPath: "/private-test")
            tmux.workflowInputGate = gate
            let prepared = gate.claim(paneID: expected.paneID)
            let previous = Task { try await gate.human(paneID: expected.paneID, editsInput: false) { await barrier.wait() } }
            while !barrier.entered {
                await Task.yield()
            }
            if phase == "workflow-active" {
                gate.reserveWorkflowAgents([expected.agentID])
            }
            let navigation = Task {
                try await tmux.sendChatNavigation(.up, instance: expected, verify: {
                    guard expected.matchesBinding(current) else { throw AgentWorkflowError("Changed source") }
                    return .init(ansi: "> ", width: 80, height: 3, cursorX: 2, cursorY: 1, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex")
                }, launch: { try $0() })
            }
            if phase != "workflow-active" {
                while gate.claim(paneID: expected.paneID).generation == prepared.generation {
                    await Task.yield()
                }
                #expect(throws: AgentWorkflowError.self) { try gate.validate(prepared) }
            }
            let workflowClaim = gate.claim(paneID: expected.paneID)
            if phase == "process" {
                current = instance(runtime: "replacement", workspace: expected.workspacePane, host: expected.hostID)
            }
            if phase == "conversation" {
                current.conversationID = "replacement"
            }
            if phase == "workflow-queued" {
                gate.reserveWorkflowAgents([expected.agentID])
            }
            barrier.release()
            try await previous.value
            do {
                try await navigation.value
                #expect(phase == "normal")
            } catch { #expect(phase != "normal") }
            #expect(writes.value == (phase == "normal" ? 1 : 0))
            try gate.validate(workflowClaim)
            gate.reserveWorkflowAgents([])
            current = expected
            try await tmux.sendChatNavigation(.down, instance: expected, verify: { .init(ansi: "> ", width: 80, height: 3, cursorX: 2, cursorY: 1, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex") }, launch: { try $0() })
            #expect(writes.value == (phase == "normal" ? 2 : 1))
            // Terminal input continues to invalidate prepared Workflow writes.
            let terminalClaim = gate.claim(paneID: expected.paneID)
            try await gate.human(paneID: expected.paneID) { }
            #expect(throws: AgentWorkflowError.self) { try gate.validate(terminalClaim) }
        }
    }
}

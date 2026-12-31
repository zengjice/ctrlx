@testable import CtrlxCore
import AntigravityPluginCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentWorkflowRetryFeedbackTests {
    private let screen = """
    ⚠ There was a network issue connecting to the server, please try again.
    Error ID: 01234567-89ab-4cde-8fab-0123456789ab-1390

    \u{1b}[38;5;253m How's the CLI experience so far? Help us improve:\u{1b}[39m
     [1] Good  [2] Fine  [3] Bad  [0] Skip

    ? for shortcuts                         auto · Gemini 4 Neon · high
    """

    @Test(arguments: ["skip", "other-plugin", "other-choice", "scrollback", "no-error", "different-footer", "visible-input", "copy", "changed", "late-change", "authorize-change", "draft", "question", "process", "conversation", "human", "revoked"])
    func skipOnlyCompleteCurrentSurvey(_ scenario: String) async throws {
        let provider: any AgentWorkflowProviding = scenario == "other-plugin"
            ? CodexPluginCore() : AntigravityPluginCore(sidecar: EchoPluginCore())
        let instance = AgentWorkflowInstance(
            hostID: UUID(), pluginID: "antigravity", processID: 17, processRuntimeID: "original",
            workspacePane: .init(serverID: "1:2", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%2", conversationID: UUID().uuidString, displayName: "agy", workingDirectory: "/work",
            capabilities: provider.workflowCapabilities, readiness: .unavailable
        )
        let replacement = AgentWorkflowInstance(
            hostID: instance.hostID, pluginID: instance.pluginID, processID: instance.processID, processRuntimeID: "new",
            workspacePane: instance.workspacePane, paneID: instance.paneID, conversationID: instance.conversationID,
            displayName: instance.displayName, workingDirectory: instance.workingDirectory, capabilities: instance.capabilities,
            readiness: .unavailable
        )
        let gate = AgentWorkflowInputGate()
        let claim = gate.claim(paneID: instance.paneID)
        var captures = 0
        var writes = 0
        var inspections = 0
        let changedAfterInspection = LockIsolated(false)
        let skip = {
            try await AgentWorkflowRetryFeedback.skipIfPresent(instance: instance, provider: provider, gate: gate, claim: claim, capture: {
                captures += 1
                var ansi = screen
                switch scenario {
                case "other-choice": ansi = ansi.replacingOccurrences(of: "[0] Skip", with: "[0] Confirm")
                case "scrollback": ansi += "\n> draft\n? for shortcuts"
                case "no-error": ansi = ansi.replacingOccurrences(of: "Error ID:", with: "Example:")
                case "different-footer": ansi += "\nAllow tool? [1] Yes [2] No"
                case "changed" where captures > 1: ansi = ansi.replacingOccurrences(of: "1390", with: "1400")
                default: break
                }
                if changedAfterInspection.value {
                    ansi = "Choose an option\n[1] Retry [2] Cancel" + String(repeating: "\n", count: screen.components(separatedBy: "\n").count - 2)
                }
                return .init(
                    ansi: ansi,
                    width: 100,
                    height: changedAfterInspection.value ? screen.components(separatedBy: "\n").count : ansi.components(separatedBy: "\n").count,
                    cursorX: scenario == "visible-input" ? 2 : 0,
                    cursorY: 4,
                    cursorVisible: scenario == "visible-input",
                    bracketedPaste: true,
                    inCopyMode: scenario == "copy",
                    foregroundCommand: "zsh"
                )
            }, inspect: {
                inspections += 1
                if scenario == "late-change", inspections == 2 {
                    changedAfterInspection.setValue(true)
                }
                var live = instance
                switch scenario {
                case "draft": live.readiness = .draft
                case "question": live.readiness = .awaitingHuman
                case "conversation": live.conversationID = UUID().uuidString
                case "process": live = replacement
                default: break
                }
                return live
            }, authorize: {
                if scenario == "authorize-change" {
                    changedAfterInspection.setValue(true)
                }
                let authorization = AgentWorkflowWriteAuthorization(expiresAt: .now.addingTimeInterval(60))
                if scenario == "revoked" {
                    authorization.revoke()
                }
                return authorization
            }, send: { snapshot, authorization in
                let commands = try AgentPromptAction.skipFeedback.commands(paneID: instance.paneID, capture: snapshot.terminal)
                #expect(commands.count == 1)
                #expect(commands[0].contains { $0 == "'send-keys' '-t' '%2' '-l' '0'" })
                try gate.perform(claim) { try authorization.perform { writes += 1 } }
            })
        }
        if scenario == "human" {
            try await gate.human(paneID: instance.paneID) { }
        }
        if scenario == "human" || scenario == "revoked" {
            await #expect(throws: AgentWorkflowError.self) { try await skip() }
        } else {
            let sent = try await skip()
            #expect(sent == (scenario == "skip"))
        }
        #expect(writes == (scenario == "skip" ? 1 : 0))
    }
}

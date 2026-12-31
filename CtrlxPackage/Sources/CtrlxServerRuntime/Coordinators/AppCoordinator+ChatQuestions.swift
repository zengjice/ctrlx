import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AppCoordinator {
    package func answerChatQuestion(_ instance: AgentWorkflowInstance, requestID: String, answers: [QuestionAnswer]) async throws {
        guard
            let core = pluginRegistry?.core(instance.pluginID) as? any PluginQuestionAnswering,
            let gate = tmuxService.workflowInputGate else {
            throw AgentWorkflowError("This Agent cannot answer questions in Chat. Open its terminal.")
        }
        try await gate.human(paneID: instance.paneID) { @MainActor [self] in
            guard let pane = windowManager.paneStates[instance.paneID] else { throw PluginResponseContext.Failure.changed }
            let context = try PluginResponseContext(pluginID: instance.pluginID, pane: pane, requestID: requestID, expectedWorkspacePane: instance.workspacePane, pendingQuestion: true)
            let claim = gate.claim(paneID: instance.paneID)
            let terminal = PluginQuestionTerminal(capture: { [self] in
                try gate.validate(claim)
                let capture = try await captureChatQuestion(instance, context: context)
                return AgentWorkflowComposerInspection.questionScreen(capture)
            }, send: { [self] input, expected in
                try gate.validate(claim)
                let capture = try await captureChatQuestion(instance, context: context)
                let screen = AgentWorkflowComposerInspection.questionScreen(capture)
                guard screen.matchesInput(expected) else {
                    throw AgentWorkflowError("The question changed before delivery. Check its terminal before trying again.")
                }
                if
                    expected.cursorVisible,
                    let expectedPrompt = CodexQuestionPrompt(lines: expected.lines, cursorRow: expected.cursorY, cursorColumn: expected.cursorX),
                    expectedPrompt.count >= 1,
                    CodexQuestionPrompt(lines: screen.lines, cursorRow: screen.cursorY, cursorColumn: screen.cursorX) != expectedPrompt {
                    throw AgentWorkflowError("The question changed before delivery. Check its terminal before trying again.")
                }
                let command: [String]
                switch input {
                case let .key(name):
                    command = ["send-keys", "-t", instance.paneID, name]
                case let .paste(text):
                    guard
                        !text.isEmpty, text.utf8.count <= AgentChatWire.maximumInputBytes,
                        !text.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\n" && $0 != "\t" }) else {
                        throw AgentWorkflowError("Enter an answer no larger than 32 KB without terminal control characters.")
                    }
                    command = ["send-keys", "-t", instance.paneID, "-l", "--", "\u{1b}[200~" + text + "\u{1b}[201~"]
                }
                let commands = try AgentWorkflowTmuxSubmission.guardedCommands([command], paneID: instance.paneID, capture: capture)
                let result = try await tmuxService.runWorkspaceCommand(commands, target: instance.paneID, identity: instance.workspacePane) { [self] launch in
                    try gate.perform(claim) {
                        try validateChatQuestion(instance, context: context)
                        try launch()
                    }
                }
                guard result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) != AgentWorkflowTmuxSubmission.rejection else {
                    throw AgentWorkflowError("The terminal changed before answering. Open Terminal to review it.")
                }
            })
            // One human action, including native navigation and paste. Do not let
            // another Viewer or an automatic workflow interleave its input.
            try await core.answerQuestion(sessionID: instance.paneID, requestID: requestID, answers: answers, activeRequestIDs: Set(pane.agentSession?.pendingQuestionIDs ?? []), terminal: terminal)
        }
    }

    private func validateChatQuestion(_ instance: AgentWorkflowInstance, context: PluginResponseContext) throws {
        try context.validate(pluginID: instance.pluginID, paneID: instance.paneID, pane: windowManager.paneStates[instance.paneID])
        @Dependency(AgentSessionIdentityClient.self) var identities
        guard
            identities.runtimeID(String(instance.processID)) == instance.processRuntimeID,
            windowManager.currentAgentBinding(forPane: instance.paneID)?.matches(instance) == true else {
            throw AgentWorkflowError("The Agent process changed. Refresh its Chat before answering.")
        }
    }

    private func captureChatQuestion(_ instance: AgentWorkflowInstance, context: PluginResponseContext) async throws -> AgentWorkflowTerminalCapture {
        try validateChatQuestion(instance, context: context)
        let capture = try await tmuxService.captureAgentTerminal(paneID: instance.paneID, identity: instance.workspacePane)
        try validateChatQuestion(instance, context: context)
        guard
            capture.bracketedPaste == true, !capture.inCopyMode,
            (20...4_096).contains(capture.width), (1...512).contains(capture.height),
            (0..<capture.height).contains(capture.cursorY), (0..<capture.width).contains(capture.cursorX),
            capture.plainLines.count >= capture.height else {
            throw AgentWorkflowError("The native question input is not ready. Open its terminal to check it.")
        }
        return capture
    }
}

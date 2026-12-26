import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

extension TmuxService {
    func captureWorkflowTerminal(_ instance: AgentWorkflowInstance, composer: AgentWorkflowComposer) async throws -> AgentWorkflowTerminalCapture {
        try await AgentWorkflowComposerInspection.settledCapture(composer: composer) {
            try await self.captureAgentTerminal(paneID: instance.paneID, identity: instance.workspacePane)
        }
    }

    func captureAgentTerminal(paneID: String, identity: WorkspacePaneIdentity) async throws -> AgentWorkflowTerminalCapture {
        let fields = ["pane_width", "pane_height", "cursor_x", "cursor_y", "cursor_flag", "bracket_paste_flag", "pane_in_mode", "pane_current_command"]
        let metadata = fields.map { "#{\($0)}" }.joined(separator: "\u{1f}")
        let result = try await runWorkspaceCommand([
            ["display-message", "-p", "-t", paneID, metadata],
            ["capture-pane", "-p", "-e", "-N", "-t", paneID],
        ], target: paneID, identity: identity)
        return try AgentWorkflowTerminalCapture.parse(result.stdoutString)
    }

    func submitWorkflowInput(
        _ instance: AgentWorkflowInstance, file: URL, images: [URL] = [], composer: AgentWorkflowComposer,
        requireIdleFooter: Bool = true,
        imagesReady: @escaping @MainActor @Sendable ([Int]) async throws -> Void,
        launch: @escaping @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void
    ) async throws {
        var capture = try await captureWorkflowTerminal(instance, composer: composer)
        guard AgentWorkflowComposerInspection.readiness(capture, composer: composer, requireIdleFooter: requireIdleFooter) == .ready else {
            throw AgentWorkflowError("The terminal input changed before submission. Nothing was sent.")
        }
        var imageNumbers: [Int] = []
        for (index, image) in images.enumerated() {
            if requireIdleFooter, AgentWorkflowComposerInspection.hasBusyBelowFooter(capture, composer: composer) {
                throw AgentWorkflowError("The Agent became busy while preparing images. Check the draft before continuing.")
            }
            let commands = try AgentWorkflowTmuxSubmission.commands(instance: instance, file: image, capture: capture, submit: false)
            let result = try await runWorkspaceCommand(commands, target: instance.paneID, identity: instance.workspacePane, launch: launch)
            guard result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) != AgentWorkflowTmuxSubmission.rejection else {
                throw AgentWorkflowError("The terminal changed while preparing images. Check the draft before continuing.")
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            repeat {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(100))
                capture = try await captureAgentTerminal(paneID: instance.paneID, identity: instance.workspacePane)
                if requireIdleFooter, AgentWorkflowComposerInspection.hasBusyBelowFooter(capture, composer: composer) {
                    throw AgentWorkflowError("The Agent became busy while preparing images. Check the draft before continuing.")
                }
                if let numbers = AgentWorkflowComposerInspection.imageNumbers(capture, composer: composer), numbers.count == index + 1, numbers.starts(with: imageNumbers) {
                    imageNumbers = numbers
                    break
                }
                guard ContinuousClock.now < deadline else {
                    throw AgentWorkflowError("The Agent did not confirm its image attachments. Check the draft; nothing will be resent.")
                }
            } while true
        }
        if !images.isEmpty {
            try await imagesReady(imageNumbers)
            if requireIdleFooter, !composer.busyFooterBelowHints.isEmpty {
                let refreshed = try await captureAgentTerminal(paneID: instance.paneID, identity: instance.workspacePane)
                guard
                    !AgentWorkflowComposerInspection.hasBusyBelowFooter(refreshed, composer: composer),
                    AgentWorkflowComposerInspection.imageNumbers(refreshed, composer: composer) == imageNumbers,
                    refreshed.foregroundCommand == capture.foregroundCommand,
                    refreshed.inCopyMode == capture.inCopyMode,
                    refreshed.bracketedPaste == capture.bracketedPaste,
                    refreshed.cursorX == capture.cursorX,
                    refreshed.cursorY == capture.cursorY,
                    refreshed.cursorVisible == capture.cursorVisible,
                    refreshed.width == capture.width,
                    refreshed.height == capture.height else {
                    throw AgentWorkflowError("The terminal changed while preparing images. Check the draft before continuing.")
                }
            }
        }
        guard !requireIdleFooter || !AgentWorkflowComposerInspection.hasBusyBelowFooter(capture, composer: composer) else {
            throw AgentWorkflowError("The Agent became busy while preparing images. Check the draft before continuing.")
        }
        let commands = try AgentWorkflowTmuxSubmission.commands(instance: instance, file: file, capture: capture)
        let result = try await runWorkspaceCommand(commands, target: instance.paneID, identity: instance.workspacePane, launch: launch)
        guard result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) != AgentWorkflowTmuxSubmission.rejection else {
            throw AgentWorkflowInputNotWritten(reason: "The foreground Agent or terminal input mode changed. Nothing was sent.")
        }
    }

    nonisolated func runHumanTmuxInput(_ arguments: [String], target: String, editsInput: Bool = true, launch: (@MainActor @Sendable (@Sendable () throws -> Void) throws -> Void)? = nil) async throws -> ProcessResult {
        guard let workflowInputGate else { return try await runTmuxCommand(arguments, launch: launch) }
        let paneID: String
        if target.first == "%", UInt64(target.dropFirst()) != nil {
            paneID = target
        } else {
            let result = try await runTmuxCommand(["display-message", "-p", "-t", target, "#{pane_id}"])
            let id = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard result.isSuccess, id.first == "%", UInt64(id.dropFirst()) != nil else { throw TmuxError.invalidPane(target: target) }
            paneID = id
        }
        return try await workflowInputGate.human(paneID: paneID, editsInput: editsInput) {
            try await self.runTmuxCommand(arguments, launch: launch)
        }
    }
}

import CtrlxCore
import CtrlxNetworking
import Foundation
import Logging

/// Executes commands received from viewers via the relay server.
///
/// Translates `CommandMessage` objects into tmux operations using `TmuxService`.
public actor TmuxCommandExecutor {
    // MARK: - Properties

    private let logger = Logger(label: "com.jicezeng.ctrlx.commandexecutor")
    private let tmuxService: TmuxService
    private let didFit: @Sendable ([FittedTerminalPane]) async -> Void
    private let sendKeystrokesIfConnected: @Sendable (String, [TmuxKey], WorkspacePaneIdentity?) async throws -> Bool
    private let sendRawInputIfConnected: @Sendable (String, Data, WorkspacePaneIdentity?) async throws -> Bool
    private let onPaneUserInteraction: @Sendable (String, WorkspacePaneIdentity?, WorkspaceTerminalInputGuard.Scope) -> Void

    // MARK: - Initialization

    public init(
        tmuxService: TmuxService,
        sendRawInputIfConnected: @escaping @Sendable (String, Data, WorkspacePaneIdentity?) async throws -> Bool = { _, _, _ in false }
    ) {
        self.didFit = { _ in }
        self.tmuxService = tmuxService
        self.onPaneUserInteraction = { _, _, _ in }
        self.sendKeystrokesIfConnected = { _, _, _ in false }
        self.sendRawInputIfConnected = sendRawInputIfConnected
    }

    package init(
        tmuxService: TmuxService,
        didFit: @escaping @Sendable ([FittedTerminalPane]) async -> Void,
        onPaneUserInteraction: @escaping @Sendable (String, WorkspacePaneIdentity?, WorkspaceTerminalInputGuard.Scope) -> Void = { _, _, _ in },
        sendKeystrokesIfConnected: @escaping @Sendable (String, [TmuxKey], WorkspacePaneIdentity?) async throws -> Bool = { _, _, _ in false },
        sendRawInputIfConnected: @escaping @Sendable (String, Data, WorkspacePaneIdentity?) async throws -> Bool
    ) {
        self.tmuxService = tmuxService
        self.didFit = didFit
        self.onPaneUserInteraction = onPaneUserInteraction
        self.sendKeystrokesIfConnected = sendKeystrokesIfConnected
        self.sendRawInputIfConnected = sendRawInputIfConnected
    }

    /// Distinguishes genuine user terminal interactions from passive probes,
    /// focus reports, and mouse-scroll/hover tracking sequences.
    package nonisolated static func isUserInteraction(_ command: CommandType) -> Bool {
        switch command {
        case let .sendKeystroke(spec):
            !spec.keystrokes.isEmpty
        case let .pasteTerminalText(spec):
            !spec.text.isEmpty
        case let .sendRawInput(spec):
            spec.data.map { !$0.isEmpty && AgentWorkflowInputGate.editsInput($0) } == true
        case .cancelOperation,
             .splitTmuxPane,
             .selectTmuxPane,
             .selectTmuxWindow:
            true
        case let .resizeTmuxPane(spec):
            spec.userInitiated == true
        default:
            false
        }
    }

    /// Matches the `WorkspaceTerminalInputGuard` scope used when validating the command.
    package nonisolated static func interactionScope(for command: CommandType) -> WorkspaceTerminalInputGuard.Scope {
        switch command {
        case .selectTmuxWindow,
             .resizeTmuxPane:
            .window
        default:
            .pane
        }
    }

    /// Called synchronously on authenticated input, before waiting for a
    /// previous command. Keep the actual tmux write in the ordered queue.
    package nonisolated func admitTerminalInput(_ command: CommandMessage, receivedAt: ContinuousClock.Instant) -> Bool {
        guard let gate = tmuxService.workflowInputGate else { return true }
        switch command.command {
        case let .sendRawInput(spec):
            guard let data = spec.data, !data.isEmpty, AgentWorkflowInputGate.editsInput(data) else { return true }
        case let .sendKeystroke(spec):
            guard !spec.keystrokes.isEmpty else { return true }
        case let .pasteTerminalText(spec):
            guard !spec.text.isEmpty else { return true }
        case let .sendDroppedFiles(spec):
            guard !spec.files.isEmpty else { return true }
        case .cancelOperation:
            break
        default:
            // Question probes are automatic. Only a verified opener writes a key.
            return true
        }
        return gate.admitEdit(paneID: command.paneId, receivedAt: receivedAt)
    }

    package enum TerminalProjection: Equatable, Sendable {
        case none
        case localPanes
        case layoutAndBroadcast
    }

    package struct TerminalExecutionResult: Sendable {
        package let response: CommandResponseMessage
        package let projection: TerminalProjection

        package var layoutChanged: Bool {
            projection == .layoutAndBroadcast
        }
    }

    /// Terminal I/O has no dependency on an observable Host UI model refresh.
    package func executeTerminal(_ command: CommandMessage) async -> TerminalExecutionResult {
        switch command.command {
        case let .resizeTmuxPane(spec):
            guard spec.userInitiated == true else {
                return .init(response: .failure(for: command.id, error: "Terminal resize requires explicit user action"), projection: .none)
            }
            do {
                let result = try await tmuxService.commitWindowFit(command.paneId, width: spec.width, height: spec.height, expectedWorkspacePane: command.expectedWorkspacePane)
                await didFit(result.panes)
                onPaneUserInteraction(command.paneId, command.expectedWorkspacePane, .window)
                return .init(response: .success(for: command.id), projection: result.changed ? .layoutAndBroadcast : .none)
            } catch { return .init(response: .failure(for: command.id, error: error.localizedDescription), projection: .none) }

        case .selectTmuxPane:
            do {
                try await tmuxService.selectPane(
                    command.paneId,
                    expectedWorkspacePane: command.expectedWorkspacePane,
                    refresh: false
                )
                onPaneUserInteraction(command.paneId, command.expectedWorkspacePane, .pane)
                return .init(response: .success(for: command.id), projection: .localPanes)
            } catch { return .init(response: .failure(for: command.id, error: error.localizedDescription), projection: .none) }

        case .selectTmuxWindow:
            do {
                try await tmuxService.selectWindow(
                    command.paneId,
                    expectedWorkspacePane: command.expectedWorkspacePane
                )
                onPaneUserInteraction(command.paneId, command.expectedWorkspacePane, .window)
                return .init(response: .success(for: command.id), projection: .localPanes)
            } catch { return .init(response: .failure(for: command.id, error: error.localizedDescription), projection: .none) }

        default:
            return .init(response: await execute(command), projection: .none)
        }
    }

    // MARK: - Command Execution

    /// Execute a command received from viewer
    /// - Parameter command: The command to execute
    /// - Returns: Response indicating success or failure
    public func execute(_ command: CommandMessage) async -> CommandResponseMessage {
        let logType = command.command.diagnosticDescription
        logger.info("Executing command", metadata: [
            "command": "\(logType)",
            "paneId": "\(command.paneId)",
        ])

        do {
            switch command.command {
            case let .sendKeystroke(spec):
                // Fall back to a tmux subprocess only when no control-mode command
                // was written, never on error (bytes may already have reached the pane).
                if try await !sendKeystrokesIfConnected(command.paneId, spec.keystrokes, command.expectedWorkspacePane) {
                    try await tmuxService.sendKeystrokes(command.paneId, keys: spec.keystrokes, expectedWorkspacePane: command.expectedWorkspacePane)
                }

            case let .pasteTerminalText(spec):
                guard spec.text.utf8.count <= PasteTerminalText.maximumUTF8Bytes else {
                    throw CommandError.invalidPayload("Clipboard text exceeds 64 KiB")
                }
                guard !spec.text.contains(DroppedPathFormatter.bracketedPasteEnd) else {
                    throw CommandError.invalidPayload("Clipboard text contains a paste-end control sequence")
                }
                guard !spec.text.isEmpty else { return .success(for: command.id) }
                try await tmuxService.loadAndPasteBuffer(
                    target: command.paneId,
                    content: spec.text,
                    bufferName: "ctrlx-paste-\(command.id.uuidString)",
                    preserveLineFeeds: true,
                    expectedWorkspacePane: command.expectedWorkspacePane
                )

            case let .expandCodexQuestions(spec):
                let handled = try await tmuxService.expandCodexQuestions(
                    paneID: command.paneId, expectedCount: spec.expectedCount,
                    expectedQuestionID: spec.expectedQuestionID,
                    expectedWorkspacePane: command.expectedWorkspacePane
                )
                return CommandResponseMessage(commandId: command.id, success: true, codexQuestionsHandled: handled)

            case let .sendRawInput(spec):
                guard let data = spec.data, !data.isEmpty else {
                    throw CommandError.invalidPayload("Invalid base64 data in sendRawInput")
                }
                // The viewer's FIFO remains the owner of ordering. Fall back
                // only when no control-mode bytes were written, never on error.
                let started = ContinuousClock.now
                defer { TerminalTransportMetrics.shared.recordDuration(.rawInputSend, since: started) }
                if try await !sendRawInputIfConnected(command.paneId, data, command.expectedWorkspacePane) {
                    try await tmuxService.sendRawBytes(command.paneId, data: data, expectedWorkspacePane: command.expectedWorkspacePane)
                }

            case .cancelOperation:
                try await tmuxService.sendKeys(command.paneId, keys: "C-c", expectedWorkspacePane: command.expectedWorkspacePane)

            case let .resizeTmuxPane(spec):
                // A tmux window has one global grid. Only a direct user action
                // may change it; legacy automatic requests omit this marker.
                guard spec.userInitiated == true else {
                    return .failure(
                        for: command.id,
                        error: "Terminal resize requires explicit user action"
                    )
                }
                try await tmuxService.fitWindow(
                    command.paneId,
                    width: spec.width,
                    height: spec.height,
                    expectedWorkspacePane: command.expectedWorkspacePane
                )

            case let .splitTmuxPane(spec):
                let newPaneId = try await tmuxService.splitPane(
                    command.paneId,
                    horizontal: spec.direction == .horizontal,
                    sizeFraction: spec.sizeFraction,
                    expectedWorkspacePane: command.expectedWorkspacePane
                )
                if spec.sizeFraction != nil {
                    _ = await tmuxService.refreshPanes()
                }
                onPaneUserInteraction(command.paneId, command.expectedWorkspacePane, .pane)
                return .success(for: command.id, paneId: newPaneId)

            case .selectTmuxPane:
                try await tmuxService.selectPane(command.paneId, expectedWorkspacePane: command.expectedWorkspacePane, refresh: false)

            case .selectTmuxWindow:
                try await tmuxService.selectWindow(command.paneId, expectedWorkspacePane: command.expectedWorkspacePane)

            case .startTerminalStream,
                 .listSessionDirectories,
                 .createSessionDirectory,
                 .prepareSessionWorktree,
                 .trustAgentHooks,
                 .agentModelControls,
                 .setAgentModelShortcuts,
                 .readDashboard,
                 .checkCtrlXAppUpdate,
                 .installCtrlXAppUpdate,
                 .manageAgentWorkflows,
                 .manageAgentSchedules,
                 .manageWorkspaceRooms,
                 .manageOrbieChat,
                 .manageAgentChat,
                 .browseFiles,
                 .browseBrowser,
                 .browseSimulator,
                 .controlSimulator,
                 .resourceTab,
                 .manageRoomNotes,
                 .manageArchivedAgents,
                 .openPaneSimulator,
                 .closeSimulator,
                 .stopTerminalStream,
                 .selectTmuxSession,
                 .captureTmuxPane,
                 .createTmuxSession,
                 .createTmuxWindow,
                 .prepareAgentFork,
                 .forkAgentSession,
                 .retryAgentHandoffDelivery,
                 .restartAgentSession,
                 .recoverWorkspacePane,
                 .setSharedTerminalLayout,
                 .moveAgentTab,
                 .editSessionTabLayout,
                 .setYoloMode,
                 .markHandled,
                 .renameTmuxSession,
                 .setSessionDescription,
                 .setSessionColor,
                 .setSessionEmoji,
                 .setSessionPinned,
                 .setSessionState,
                 .setWindowName,
                 .syncAgentSessionTitle,
                 .moveTmuxWindows,
                 .submitEditorContent,
                 .cancelEditorSession,
                 .checkRunningProcesses,
                 .killTmuxWindow,
                 .killTmuxSession,
                 .closeTerminalTab,
                 .sendDroppedFiles:
                // These commands are handled by AppCoordinator, should not reach here
                logger.warning("Command should be handled by AppCoordinator, not executor")
            }

            if Self.isUserInteraction(command.command) {
                onPaneUserInteraction(
                    command.paneId,
                    command.expectedWorkspacePane,
                    Self.interactionScope(for: command.command)
                )
            }
            logger.info("Command executed successfully", metadata: ["commandId": "\(command.id)"])
            return .success(for: command.id)

        } catch {
            logger.error("Command execution failed", metadata: [
                "commandId": "\(command.id)",
                "error": "\(error)",
            ])
            return .failure(for: command.id, error: error.localizedDescription)
        }
    }
}

// MARK: - Command Errors

package enum CommandError: LocalizedError {
    case invalidPayload(String)
    case paneNotFound(String)
    case executionFailed(String)

    package var errorDescription: String? {
        switch self {
        case let .invalidPayload(message):
            "Invalid command payload: \(message)"
        case let .paneNotFound(paneId):
            "Pane not found: \(paneId)"
        case let .executionFailed(message):
            "Command execution failed: \(message)"
        }
    }
}

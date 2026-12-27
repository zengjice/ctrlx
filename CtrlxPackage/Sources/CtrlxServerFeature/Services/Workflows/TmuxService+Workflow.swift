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

    private nonisolated static let captureTerminalFields = [
        "pane_width", "pane_height", "cursor_x", "cursor_y",
        "cursor_flag", "bracket_paste_flag", "pane_in_mode", "pane_current_command",
    ]

    private nonisolated static var captureTerminalMetadataFormat: String {
        captureTerminalFields.map { "#{\($0)}" }.joined(separator: "\u{1f}")
    }

    nonisolated func captureAgentTerminal(paneID: String, identity: WorkspacePaneIdentity) async throws -> AgentWorkflowTerminalCapture {
        let result = try await runWorkspaceCommand([
            ["display-message", "-p", "-t", paneID, Self.captureTerminalMetadataFormat],
            ["capture-pane", "-p", "-e", "-N", "-t", paneID],
        ], target: paneID, identity: identity)
        return try AgentWorkflowTerminalCapture.parse(result.stdoutString)
    }

    /// Captures multiple workflow terminals in guarded tmux batches (chunks of 16,
    /// staying well below tmux's 16 KiB command limit) with per-pane `if-shell -F`
    /// workspace identity verification. If a chunk fails or returns unexpected framing
    /// (for example, a pane closed mid-chunk), falls back cleanly to per-pane capture
    /// so healthy panes still succeed and the exact failing pane surfaces its error.
    nonisolated func captureAgentTerminals(
        _ targets: [(paneID: String, identity: WorkspacePaneIdentity)]
    ) async -> [String: Result<AgentWorkflowTerminalCapture, any Error>] {
        guard !targets.isEmpty else { return [:] }
        if targets.count == 1 {
            let target = targets[0]
            do {
                let capture = try await captureAgentTerminal(paneID: target.paneID, identity: target.identity)
                return [target.paneID: .success(capture)]
            } catch {
                return [target.paneID: .failure(error)]
            }
        }

        let chunkSize = 16
        let maxBatchConcurrency = 4
        let maxFallbackConcurrency = 4
        let chunks = stride(from: 0, to: targets.count, by: chunkSize).map {
            Array(targets[$0..<min($0 + chunkSize, targets.count)])
        }

        var combined: [String: Result<AgentWorkflowTerminalCapture, any Error>] = [:]
        combined.reserveCapacity(targets.count)
        var fallbackTargets: [(paneID: String, identity: WorkspacePaneIdentity)] = []

        await withTaskGroup(of: (Int, [(String, Result<AgentWorkflowTerminalCapture, any Error>)]?).self) { group in
            var nextChunkIndex = 0
            let initialCount = min(maxBatchConcurrency, chunks.count)
            for _ in 0..<initialCount {
                let index = nextChunkIndex
                nextChunkIndex += 1
                let chunk = chunks[index]
                group.addTask {
                    let batched = await self.tryCaptureAgentTerminalChunkBatched(chunk)
                    return (index, batched)
                }
            }
            for await (index, batched) in group {
                if let batched {
                    for (paneID, result) in batched {
                        combined[paneID] = result
                    }
                } else {
                    fallbackTargets.append(contentsOf: chunks[index])
                }
                if nextChunkIndex < chunks.count {
                    let next = nextChunkIndex
                    nextChunkIndex += 1
                    let chunk = chunks[next]
                    group.addTask {
                        let batched = await self.tryCaptureAgentTerminalChunkBatched(chunk)
                        return (next, batched)
                    }
                }
            }
        }

        if !fallbackTargets.isEmpty {
            await withTaskGroup(of: (String, Result<AgentWorkflowTerminalCapture, any Error>).self) { group in
                var nextIndex = 0
                let initialCount = min(maxFallbackConcurrency, fallbackTargets.count)
                for _ in 0..<initialCount {
                    let target = fallbackTargets[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await self.captureAgentTerminalOutcome(target)
                    }
                }
                for await (paneID, result) in group {
                    combined[paneID] = result
                    if nextIndex < fallbackTargets.count {
                        let target = fallbackTargets[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            await self.captureAgentTerminalOutcome(target)
                        }
                    }
                }
            }
        }
        return combined
    }

    /// Bind the awaited capture before returning the `(String, Result)` tuple so
    /// Swift 6.4 `-O` cannot elide the `paneID` store across the throwing suspension.
    private nonisolated func captureAgentTerminalOutcome(
        _ target: (paneID: String, identity: WorkspacePaneIdentity)
    ) async -> (String, Result<AgentWorkflowTerminalCapture, any Error>) {
        do {
            let capture = try await captureAgentTerminal(paneID: target.paneID, identity: target.identity)
            return (target.paneID, .success(capture))
        } catch {
            return (target.paneID, .failure(error))
        }
    }

    private nonisolated func tryCaptureAgentTerminalChunkBatched(
        _ chunk: [(paneID: String, identity: WorkspacePaneIdentity)]
    ) async -> [(String, Result<AgentWorkflowTerminalCapture, any Error>)]? {
        let nonce = "__ctrlx_cap_\(UUID().uuidString)__"
        let sep = "\u{1f}"
        let metadata = Self.captureTerminalMetadataFormat
        var arguments: [String] = []
        arguments.reserveCapacity(chunk.count * 8)

        for (index, target) in chunk.enumerated() {
            let serverParts = target.identity.serverID.split(separator: ":", omittingEmptySubsequences: false)
            guard
                target.paneID.first == "%", UInt64(target.paneID.dropFirst()) != nil,
                serverParts.count == 2, serverParts.allSatisfy({ UInt64($0) != nil }) else {
                return nil
            }
            if index > 0 {
                arguments.append(";")
            }
            let condition = "#{&&:#{==:#{pid}:#{start_time},\(target.identity.serverID)},#{==:#{\(WorkspaceTmuxRecovery.paneKey)},\(target.identity.paneID.uuidString)}}"
            let quotedPane = target.paneID.posixSingleQuoted
            // Escape `%` as `%%` so `tmux display-message -p`'s strftime expansion preserves literal `%N` pane IDs.
            let escapedPane = target.paneID.replacingOccurrences(of: "%", with: "%%")
            let headerFormat = "\(nonce)\(sep)\(escapedPane)\(sep)\(metadata)".posixSingleQuoted
            let body = "display-message -p -t \(quotedPane) \(headerFormat) ; capture-pane -p -e -N -t \(quotedPane)"
            let rejectFormat = "\(nonce)\(sep)\(escapedPane)\(sep)\(WorkspaceTerminalInputGuard.rejection)".posixSingleQuoted
            let failure = "display-message -p \(rejectFormat)"
            arguments += ["if-shell", "-F", "-t", target.paneID, condition, body, failure]
        }

        let result: ProcessResult
        do {
            result = try await runTmuxCommand(arguments)
        } catch {
            return nil
        }
        guard result.isSuccess else { return nil }
        return Self.parseBatchedTerminalCaptures(result.stdoutString, nonce: nonce, expectedPanes: chunk.map(\.paneID))
    }

    nonisolated static func parseBatchedTerminalCaptures(
        _ output: String,
        nonce: String,
        expectedPanes: [String]
    ) -> [(String, Result<AgentWorkflowTerminalCapture, any Error>)]? {
        let prefix = nonce + "\u{1f}"
        guard output.hasPrefix(prefix) else { return nil }
        let body = output.dropFirst(prefix.count)
        let rawSegments = body.components(separatedBy: "\n" + prefix)
        guard rawSegments.count == expectedPanes.count else { return nil }

        var parsed: [(String, Result<AgentWorkflowTerminalCapture, any Error>)] = []
        parsed.reserveCapacity(expectedPanes.count)
        for (index, segment) in rawSegments.enumerated() {
            let expectedPaneID = expectedPanes[index]
            let panePrefix = expectedPaneID + "\u{1f}"
            guard segment.hasPrefix(panePrefix) else { return nil }
            let remainder = String(segment.dropFirst(panePrefix.count))
            let trimmed = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == WorkspaceTerminalInputGuard.rejection {
                parsed.append((expectedPaneID, .failure(TmuxError.commandFailed(message: WorkspaceTerminalInputGuard.rejectionMessage))))
                continue
            }
            // Re-attach the newline consumed as the delimiter between consecutive segments
            // so the parsed ANSI matches single-pane `captureAgentTerminal` output verbatim.
            let payload = index + 1 < rawSegments.count ? remainder + "\n" : remainder
            do {
                let capture = try AgentWorkflowTerminalCapture.parse(payload)
                parsed.append((expectedPaneID, .success(capture)))
            } catch {
                return nil
            }
        }
        return parsed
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

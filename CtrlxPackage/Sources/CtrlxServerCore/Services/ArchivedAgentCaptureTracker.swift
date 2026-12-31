import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

package struct TmuxCloseArchiveRequest: Sendable {
    package let kind: WorkspaceRecoveryCloseRequest.Kind
    package let target: String
    package let serverID: String?
    package let runtimeID: String?
    package let identity: UUID?
    package let skipArchive: Bool
    package let archiveNote: String?
    package let refreshBeforePhysicalCloseCheck: (@MainActor @Sendable () async throws -> Void)?
    package let beforePhysicalCloseCheck: (@MainActor @Sendable () throws -> Void)?

    package init(
        kind: WorkspaceRecoveryCloseRequest.Kind,
        target: String,
        serverID: String?,
        runtimeID: String?,
        identity: UUID?,
        skipArchive: Bool,
        archiveNote: String?,
        refreshBeforePhysicalCloseCheck: (@MainActor @Sendable () async throws -> Void)? = nil,
        beforePhysicalCloseCheck: (@MainActor @Sendable () throws -> Void)? = nil
    ) {
        self.kind = kind
        self.target = target
        self.serverID = serverID
        self.runtimeID = runtimeID
        self.identity = identity
        self.skipArchive = skipArchive
        self.archiveNote = archiveNote
        self.refreshBeforePhysicalCloseCheck = refreshBeforePhysicalCloseCheck
        self.beforePhysicalCloseCheck = beforePhysicalCloseCheck
    }
}

/// Tracks verified coding-agent session identities and lightweight display metadata
/// per stable pane UUID while tabs are live (and after `/exit` until closed or replaced).
@MainActor
final package class ArchivedAgentCaptureTracker {
    package init() { }

    package struct ForkLineage: Equatable, Sendable {
        package let sourceTitle: String
        package let sourceSessionID: String
    }

    package struct TrackedSession: Equatable, Sendable {
        package let paneID: UUID
        package let serverID: String
        package var roomID: UUID
        package var roomName: String
        package let pluginID: String
        package var providerID: String?
        package let sessionID: String
        package var processRuntimeID: String?
        package var title: String
        package var projectPath: String
        package var gitBranch: String?
        package var firstPromptPreview: String?
        package var lastReplyPreview: String?
        package var forkedFromTitle: String?
        package var forkedFromSessionID: String?
        package var hasConversationEvidence: Bool
        package var descriptor: AgentResumeDescriptor?
        package var lastActiveAt: Date
        package var agentExited: Bool
        package var autoFollowTitle: Bool?
    }

    private var trackedByPane: [UUID: TrackedSession] = [:]
    private var forkLineageByPane: [UUID: ForkLineage] = [:]
    private var forkLineageByRuntimePaneID: [String: ForkLineage] = [:]
    private var inFlightClosePaneIDs: Set<UUID> = []
    private var skippedArchivePaneIDs: Set<UUID> = []

    /// Records fork lineage when creating a new forked tab so its eventual archive remembers its parent.
    /// Lineage is consumed once by the first verified session in the pane and never inherited by later sessions.
    package func recordForkLineage(
        paneID: UUID?,
        runtimePaneID: String?,
        sourceTitle: String,
        sourceSessionID: String
    ) {
        let trimmedTitle = ArchivedAgentsWire.bounded(sourceTitle, limit: ArchivedAgentsWire.maxTitleChars)
        guard !trimmedTitle.isEmpty, !sourceSessionID.isEmpty else { return }
        let lineage = ForkLineage(sourceTitle: trimmedTitle, sourceSessionID: sourceSessionID)
        if let paneID {
            if var existing = trackedByPane[paneID] {
                existing.forkedFromTitle = trimmedTitle
                existing.forkedFromSessionID = sourceSessionID
                trackedByPane[paneID] = existing
                forkLineageByPane.removeValue(forKey: paneID)
            } else {
                forkLineageByPane[paneID] = lineage
            }
            if let runtimePaneID, !runtimePaneID.isEmpty {
                forkLineageByRuntimePaneID.removeValue(forKey: runtimePaneID)
            }
        } else if let runtimePaneID, !runtimePaneID.isEmpty {
            forkLineageByRuntimePaneID[runtimePaneID] = lineage
        }
    }

    /// Updates or invalidates tracked metadata from a live `PaneState`.
    /// A new conversation or plugin in the same pane immediately replaces the previous entry.
    package func observeLivePane(
        _ pane: PaneState,
        descriptor: AgentResumeDescriptor? = nil,
        autoFollowTitle: Bool? = nil,
        now: Date = Date()
    ) {
        guard let identity = pane.workspaceIdentity else { return }
        let paneUUID = identity.paneID
        if let runtimeLineage = forkLineageByRuntimePaneID.removeValue(forKey: pane.paneId) {
            if trackedByPane[paneUUID] == nil {
                forkLineageByPane[paneUUID] = runtimeLineage
            } else if trackedByPane[paneUUID]?.forkedFromSessionID == nil {
                trackedByPane[paneUUID]?.forkedFromTitle = runtimeLineage.sourceTitle
                trackedByPane[paneUUID]?.forkedFromSessionID = runtimeLineage.sourceSessionID
            }
        }
        guard
            let session = pane.agentSession,
            let rawSessionID = pane.effectiveControlConversationID ?? pane.claudeSessionID,
            !rawSessionID.isEmpty,
            AgentForkSource.isValidSessionID(rawSessionID, pluginID: session.pluginID) else {
            // Keep exited snapshot if the pane merely dropped back to shell; otherwise ignore empty panes.
            if var existing = trackedByPane[paneUUID], existing.agentExited {
                updateMutableRoomMetadata(&existing, from: pane, autoFollowTitle: autoFollowTitle)
                trackedByPane[paneUUID] = existing
            }
            return
        }

        let title = resolvedTitle(for: pane)
        let projectPath = resolvedProjectPath(for: pane, fallbackDescriptor: descriptor)
        let evidence = Self.hasImmediateEvidence(in: pane)
        let replyPreview = Self.extractImmediateReplyPreview(from: pane)
        let promptPreview = Self.extractImmediatePromptPreview(from: pane)

        if var existing = trackedByPane[paneUUID] {
            let sameConversation = existing.serverID == identity.serverID
                && existing.pluginID == session.pluginID
                && existing.sessionID == rawSessionID
            let sameProcess = existing.processRuntimeID == nil
                || session.processRuntimeID == nil
                || existing.processRuntimeID == session.processRuntimeID

            if sameConversation, sameProcess {
                existing.roomID = identity.sessionID
                existing.roomName = pane.sessionName
                existing.title = title
                if !projectPath.isEmpty {
                    existing.projectPath = projectPath
                }
                if let branch = pane.gitBranch, !branch.isEmpty {
                    existing.gitBranch = branch
                }
                if let runtime = session.processRuntimeID {
                    existing.processRuntimeID = runtime
                }
                if let descriptor, descriptor.pluginID == session.pluginID, descriptor.sessionID == rawSessionID {
                    existing.descriptor = descriptor
                    if let provider = descriptor.providerID {
                        existing.providerID = provider
                    }
                }
                if let promptPreview, existing.firstPromptPreview == nil {
                    existing.firstPromptPreview = promptPreview
                }
                if let replyPreview {
                    existing.lastReplyPreview = replyPreview
                }
                if existing.forkedFromSessionID == nil, let lineage = forkLineageByPane.removeValue(forKey: paneUUID) {
                    existing.forkedFromTitle = lineage.sourceTitle
                    existing.forkedFromSessionID = lineage.sourceSessionID
                }
                existing.hasConversationEvidence = existing.hasConversationEvidence || evidence
                existing.lastActiveAt = max(existing.lastActiveAt, pane.lastAgentActivityAt ?? now)
                existing.agentExited = false
                if let autoFollowTitle {
                    existing.autoFollowTitle = autoFollowTitle
                }
                trackedByPane[paneUUID] = existing
                return
            }
            // A different conversation or plugin took over this pane — invalidate the prior binding
            // and discard any unconsumed fork lineage so the new session never inherits it.
            trackedByPane.removeValue(forKey: paneUUID)
            forkLineageByPane.removeValue(forKey: paneUUID)
        }

        let lineage = forkLineageByPane.removeValue(forKey: paneUUID)
        let validDescriptor = (descriptor?.pluginID == session.pluginID && descriptor?.sessionID == rawSessionID) ? descriptor : nil
        trackedByPane[paneUUID] = TrackedSession(
            paneID: paneUUID,
            serverID: identity.serverID,
            roomID: identity.sessionID,
            roomName: pane.sessionName,
            pluginID: session.pluginID,
            providerID: validDescriptor?.providerID,
            sessionID: rawSessionID,
            processRuntimeID: session.processRuntimeID,
            title: title,
            projectPath: projectPath,
            gitBranch: pane.gitBranch,
            firstPromptPreview: promptPreview,
            lastReplyPreview: replyPreview,
            forkedFromTitle: lineage?.sourceTitle,
            forkedFromSessionID: lineage?.sourceSessionID,
            hasConversationEvidence: evidence,
            descriptor: validDescriptor,
            lastActiveAt: pane.lastAgentActivityAt ?? now,
            agentExited: false,
            autoFollowTitle: autoFollowTitle
        )
    }

    /// Stamps a freshly captured `AgentResumeDescriptor` onto the matching live tracked session.
    package func updateDescriptor(
        _ descriptor: AgentResumeDescriptor,
        forPane paneID: UUID,
        serverID: String,
        processRuntimeID: String?
    ) {
        guard var existing = trackedByPane[paneID] else { return }
        guard
            existing.serverID == serverID,
            existing.pluginID == descriptor.pluginID,
            existing.sessionID == descriptor.sessionID,
            existing.processRuntimeID == nil || processRuntimeID == nil || existing.processRuntimeID == processRuntimeID else {
            return
        }
        existing.descriptor = descriptor
        if let provider = descriptor.providerID {
            existing.providerID = provider
        }
        if !descriptor.projectPath.isEmpty {
            existing.projectPath = descriptor.projectPath
        }
        trackedByPane[paneID] = existing
    }

    /// Stamps extracted prompt/reply previews onto the matching tracked session.
    package func updatePreviews(
        firstPrompt: String?,
        lastReply: String?,
        hasConversationEvidence: Bool,
        forPane paneID: UUID,
        pluginID: String,
        sessionID: String
    ) {
        guard var existing = trackedByPane[paneID] else { return }
        guard existing.pluginID == pluginID, existing.sessionID == sessionID else { return }
        if
            let firstPrompt = ArchivedAgentsWire.normalizedOptional(firstPrompt, limit: ArchivedAgentsWire.maxFirstPromptChars),
            existing.firstPromptPreview == nil {
            existing.firstPromptPreview = firstPrompt
        }
        if let lastReply = ArchivedAgentsWire.normalizedOptional(lastReply, limit: ArchivedAgentsWire.maxLastReplyChars) {
            existing.lastReplyPreview = lastReply
        }
        existing.hasConversationEvidence = existing.hasConversationEvidence || hasConversationEvidence
        trackedByPane[paneID] = existing
    }

    /// Invoked right BEFORE `MirrorWindowManager.clearAgentSessionState` clears `pane.agentSession`
    /// so `/exit` followed by tab close retains the verified conversation binding.
    package func noteAgentSessionWillClear(
        _ pane: PaneState,
        descriptor: AgentResumeDescriptor? = nil,
        autoFollowTitle: Bool? = nil,
        now: Date = Date()
    ) {
        observeLivePane(pane, descriptor: descriptor, autoFollowTitle: autoFollowTitle, now: now)
        guard let paneUUID = pane.workspaceIdentity?.paneID else { return }
        if var tracked = trackedByPane[paneUUID] {
            tracked.agentExited = true
            trackedByPane[paneUUID] = tracked
        }
    }

    package func trackedSession(forPane paneID: UUID) -> TrackedSession? {
        trackedByPane[paneID]
    }

    package func removeTrackedSession(forPane paneID: UUID) {
        trackedByPane.removeValue(forKey: paneID)
        forkLineageByPane.removeValue(forKey: paneID)
    }

    // MARK: - Close Transaction Coordination

    package var hasExplicitCloseInFlight: Bool {
        !inFlightClosePaneIDs.isEmpty
    }

    package func isExplicitCloseInFlight(for paneID: UUID) -> Bool {
        inFlightClosePaneIDs.contains(paneID)
    }

    package func markExplicitCloseInFlight(paneIDs: [UUID], skipArchive: Bool) {
        inFlightClosePaneIDs.formUnion(paneIDs)
        if skipArchive {
            skippedArchivePaneIDs.formUnion(paneIDs)
        }
    }

    package func finishExplicitClose(paneIDs: [UUID], succeeded: Bool) {
        inFlightClosePaneIDs.subtract(paneIDs)
        if !succeeded {
            skippedArchivePaneIDs.subtract(paneIDs)
        }
    }

    package func consumeNaturalExitEligibility(for paneID: UUID) -> Bool {
        if inFlightClosePaneIDs.contains(paneID) {
            return false
        }
        if skippedArchivePaneIDs.remove(paneID) != nil {
            trackedByPane.removeValue(forKey: paneID)
            forkLineageByPane.removeValue(forKey: paneID)
            return false
        }
        return true
    }

    /// Builds a persistable `ArchivedAgentRecord` from tracked state when verified & non-empty.
    package func makeRecord(
        from tracked: TrackedSession,
        archiveNote: String?,
        archivedAt: Date,
        canResume: Bool,
        canFork: Bool
    ) -> ArchivedAgentRecord? {
        guard
            tracked.hasConversationEvidence,
            let descriptor = tracked.descriptor,
            !descriptor.projectPath.isEmpty,
            AgentForkSource.isValidSessionID(tracked.sessionID, pluginID: tracked.pluginID) else {
            return nil
        }
        let summary = ArchivedAgentTabSummary(
            id: UUID(),
            roomID: tracked.roomID,
            roomName: tracked.roomName,
            pluginID: tracked.pluginID,
            providerID: tracked.providerID ?? descriptor.providerID,
            sessionID: tracked.sessionID,
            title: tracked.title,
            projectPath: descriptor.projectPath,
            gitBranch: tracked.gitBranch,
            firstPromptPreview: tracked.firstPromptPreview,
            lastReplyPreview: tracked.lastReplyPreview,
            note: archiveNote,
            forkedFromTitle: tracked.forkedFromTitle,
            forkedFromSessionID: tracked.forkedFromSessionID,
            isPinned: false,
            archivedAt: archivedAt,
            lastActiveAt: tracked.lastActiveAt,
            canResume: canResume,
            canFork: canFork
        )
        return ArchivedAgentRecord(
            summary: summary,
            descriptor: descriptor,
            autoFollowTitle: tracked.autoFollowTitle
        )
    }

    // MARK: - Bounded Off-MainActor Transcript Preview Extraction

    package struct ExtractedPreview: Sendable {
        package let firstPrompt: String?
        package let lastReply: String?
        package let hasUserMessage: Bool

        package init(firstPrompt: String?, lastReply: String?, hasUserMessage: Bool) {
            self.firstPrompt = firstPrompt
            self.lastReply = lastReply
            self.hasUserMessage = hasUserMessage
        }
    }

    /// Reads at most the first user message and last assistant reply from a native chat source
    /// off the MainActor using bounded chunked streaming so closing tabs never stalls UI,
    /// caps memory, and still recognizes single-turn user messages containing large base64 images.
    package nonisolated static func extractTranscriptPreview(
        from source: AgentChatSource,
        maxBytes: Int = 512 * 1_024
    ) throws -> ExtractedPreview {
        let fileURL = URL(fileURLWithPath: source.path)
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize > 0 else {
            return ExtractedPreview(firstPrompt: nil, lastReply: nil, hasUserMessage: false)
        }
        try handle.seek(toOffset: 0)

        let lineBudget = max(4 * 1_024, maxBytes)
        let chunkSize = min(256 * 1_024, lineBudget)
        let edgeBudget = 4 * 1_024

        var firstPrompt: String?
        var lastReply: String?
        var hasUserMessage = false
        var sawFirstUserTurn = false

        var lineBuffer = Data()
        var oversizedPrefix = Data()
        var oversizedSuffix = Data()
        var lineOversized = false

        func processLine() {
            defer {
                lineBuffer.removeAll(keepingCapacity: true)
                oversizedPrefix.removeAll(keepingCapacity: true)
                oversizedSuffix.removeAll(keepingCapacity: true)
                lineOversized = false
            }
            if !lineOversized {
                guard !lineBuffer.isEmpty, let record = try? source.project(lineBuffer) else { return }
                if let input = record.input?.trimmingCharacters(in: .whitespacesAndNewlines), !input.isEmpty {
                    hasUserMessage = true
                    if !sawFirstUserTurn {
                        sawFirstUserTurn = true
                        firstPrompt = ArchivedAgentsWire.bounded(input, limit: ArchivedAgentsWire.maxFirstPromptChars)
                    }
                }
                for part in record.parts {
                    if case let .reply(text) = part {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            lastReply = ArchivedAgentsWire.bounded(trimmed, limit: ArchivedAgentsWire.maxLastReplyChars)
                        }
                    }
                }
                return
            }
            // Oversized line (e.g., user turn with multi-MB embedded base64 image): inspect edges only.
            let prefixText = Self.decodeUTF8Edge(oversizedPrefix, trimLeading: false)
            let suffixText = Self.decodeUTF8Edge(oversizedSuffix, trimLeading: true)
            let combined = prefixText + "\n" + suffixText
            let isNonUser = combined.contains("\"role\":\"assistant\"")
                || combined.contains("\"role\": \"assistant\"")
                || combined.contains("\"type\":\"assistant\"")
                || combined.contains("\"type\": \"assistant\"")
                || combined.contains("\"type\":\"custom\"")
                || combined.contains("\"type\": \"custom\"")
            let isUser = combined.contains("\"role\":\"user\"")
                || combined.contains("\"role\": \"user\"")
                || combined.contains("\"type\":\"user\"")
                || combined.contains("\"type\": \"user\"")
            if isUser, !isNonUser {
                hasUserMessage = true
                if !sawFirstUserTurn {
                    sawFirstUserTurn = true
                    if let extracted = Self.extractOversizedPromptText(prefixText: prefixText, suffixText: suffixText) {
                        firstPrompt = ArchivedAgentsWire.bounded(extracted, limit: ArchivedAgentsWire.maxFirstPromptChars)
                    }
                }
            }
        }

        func appendFragment(_ fragment: Data.SubSequence) {
            guard !fragment.isEmpty else { return }
            if !lineOversized {
                if lineBuffer.count + fragment.count <= lineBudget {
                    lineBuffer.append(contentsOf: fragment)
                } else {
                    lineOversized = true
                    oversizedPrefix = Data(lineBuffer.prefix(edgeBudget))
                    if oversizedPrefix.count < edgeBudget {
                        oversizedPrefix.append(contentsOf: fragment.prefix(edgeBudget - oversizedPrefix.count))
                    }
                    oversizedSuffix = Data(lineBuffer.suffix(edgeBudget))
                    oversizedSuffix.append(contentsOf: fragment.suffix(edgeBudget))
                    if oversizedSuffix.count > edgeBudget {
                        oversizedSuffix = Data(oversizedSuffix.suffix(edgeBudget))
                    }
                    lineBuffer.removeAll(keepingCapacity: false)
                }
            } else {
                if oversizedPrefix.count < edgeBudget {
                    oversizedPrefix.append(contentsOf: fragment.prefix(edgeBudget - oversizedPrefix.count))
                }
                if fragment.count >= edgeBudget {
                    oversizedSuffix = Data(fragment.suffix(edgeBudget))
                } else {
                    oversizedSuffix.append(contentsOf: fragment)
                    if oversizedSuffix.count > edgeBudget {
                        oversizedSuffix = Data(oversizedSuffix.suffix(edgeBudget))
                    }
                }
            }
        }

        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            var cursor = chunk.startIndex
            while cursor < chunk.endIndex {
                if let newline = chunk[cursor...].firstIndex(of: UInt8(ascii: "\n")) {
                    appendFragment(chunk[cursor..<newline])
                    processLine()
                    cursor = chunk.index(after: newline)
                } else {
                    appendFragment(chunk[cursor..<chunk.endIndex])
                    break
                }
            }
        }
        if !lineBuffer.isEmpty || lineOversized {
            processLine()
        }
        return ExtractedPreview(firstPrompt: firstPrompt, lastReply: lastReply, hasUserMessage: hasUserMessage)
    }

    private nonisolated static func extractOversizedPromptText(prefixText: String, suffixText: String) -> String? {
        for candidate in [prefixText, suffixText] {
            for key in ["text", "content", "input"] {
                if let value = extractJSONStringValue(forKey: key, in: candidate) {
                    return value
                }
            }
        }
        return nil
    }

    private nonisolated static func extractJSONStringValue(forKey key: String, in text: String) -> String? {
        let token = "\"\(key)\""
        var searchStart = text.startIndex
        while let range = text.range(of: token, range: searchStart..<text.endIndex) {
            searchStart = range.upperBound
            var idx = range.upperBound
            while idx < text.endIndex, text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex, text[idx] == ":" else { continue }
            idx = text.index(after: idx)
            while idx < text.endIndex, text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex, text[idx] == "\"" else { continue }
            let startQuote = idx
            idx = text.index(after: idx)
            var escaped = false
            while idx < text.endIndex {
                let ch = text[idx]
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    let rawLiteral = String(text[startQuote...idx])
                    if let decoded = try? JSONDecoder().decode(String.self, from: Data(rawLiteral.utf8)) {
                        let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            return trimmed
                        }
                    }
                    break
                }
                idx = text.index(after: idx)
            }
        }
        return nil
    }

    private nonisolated static func decodeUTF8Edge(_ data: Data, trimLeading: Bool) -> String {
        guard !data.isEmpty else { return "" }
        for lead in 0..<(trimLeading ? 4 : 1) {
            var candidate = lead > 0 ? data.dropFirst(min(lead, data.count)) : data
            for _ in 0..<4 {
                if let text = String(bytes: candidate, encoding: .utf8) {
                    return text
                }
                guard !candidate.isEmpty else { break }
                candidate = candidate.dropLast()
            }
        }
        return ""
    }

    // MARK: - Private Helpers

    private func updateMutableRoomMetadata(_ tracked: inout TrackedSession, from pane: PaneState, autoFollowTitle: Bool? = nil) {
        if let identity = pane.workspaceIdentity {
            tracked.roomID = identity.sessionID
        }
        if !pane.sessionName.isEmpty {
            tracked.roomName = pane.sessionName
        }
        let title = resolvedTitle(for: pane)
        if !title.isEmpty {
            tracked.title = title
        }
        if let branch = pane.gitBranch, !branch.isEmpty {
            tracked.gitBranch = branch
        }
        if let autoFollowTitle {
            tracked.autoFollowTitle = autoFollowTitle
        }
    }

    private func resolvedTitle(for pane: PaneState) -> String {
        if let custom = pane.customDescription?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return ArchivedAgentsWire.bounded(custom, limit: ArchivedAgentsWire.maxTitleChars)
        }
        let windowName = pane.windowName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !windowName.isEmpty {
            return ArchivedAgentsWire.bounded(windowName, limit: ArchivedAgentsWire.maxTitleChars)
        }
        return pane.agentSession?.displayName ?? pane.sessionName
    }

    private func resolvedProjectPath(for pane: PaneState, fallbackDescriptor: AgentResumeDescriptor?) -> String {
        if let detected = pane.agentSession?.detectedProjectPath, !detected.isEmpty {
            return detected
        }
        if let current = pane.currentPath, !current.isEmpty {
            return current
        }
        return fallbackDescriptor?.projectPath ?? ""
    }

    package static func hasImmediateEvidence(in pane: PaneState) -> Bool {
        if pane.recap != nil {
            return true
        }
        if pane.agentSession?.completionTurn != nil {
            return true
        }
        if let state = pane.agentSession?.state {
            switch state {
            case .doneWorking,
                 .awaitingPlanApproval,
                 .awaitingPermission,
                 .awaitingReplies,
                 .working:
                return true
            case .idle:
                break
            }
        }
        return false
    }

    private static func extractImmediateReplyPreview(from pane: PaneState) -> String? {
        if let reply = pane.recap?.summary, !reply.isEmpty {
            return ArchivedAgentsWire.normalizedOptional(reply, limit: ArchivedAgentsWire.maxLastReplyChars)
        }
        if case let .doneWorking(summary) = pane.agentSession?.state, let summary, !summary.isEmpty {
            return ArchivedAgentsWire.normalizedOptional(summary, limit: ArchivedAgentsWire.maxLastReplyChars)
        }
        return nil
    }

    private static func extractImmediatePromptPreview(from _: PaneState) -> String? {
        nil
    }
}

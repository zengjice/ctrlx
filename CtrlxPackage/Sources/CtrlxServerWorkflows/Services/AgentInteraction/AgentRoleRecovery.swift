import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Logging

/// Retains only native resume evidence for associated roles. Closing a tab never
/// launches anything. Explicit Resume reuses a stopped terminal or creates a new pane.
package actor AgentRoleRecovery {
    package typealias NotLaunched = AgentRoleNotLaunchedError
    package struct Starting: Error { }
    package static let launchTokenOption = AgentLaunchTokens.roleResumeOption

    package struct Entry: Codable, Equatable, Sendable {
        package let agentID: AgentID
        package var descriptor: AgentResumeDescriptor?
        package var identity: AgentSessionIdentity?
        package var windowName: String?
        package var issue: String?
        // Older releases erased both replacements and normal exits. Only new,
        // confirmed replacements prohibit rebuilding evidence from a saved role.
        package var invalidated: Bool?
        package var intent: Intent?
        package var pendingTitleSync: PendingTitleSync?
    }

    package struct Intent: Codable, Equatable, Sendable {
        package let id: UUID
        package var attempted = false
        package var pane: WorkspacePaneIdentity?
        package var inPlace: Bool?
        package var title: String?
        package var titleSyncDone: Bool?
        package var previousWindowName: String?
        package var windowTitleApplied: Bool?
    }

    package struct WindowBaseline: Equatable, Sendable {
        package let windowID: UUID
        package let windowName: String
        package let renameRevision: UInt64?

        package init(windowID: UUID, windowName: String, renameRevision: UInt64?) {
            self.windowID = windowID
            self.windowName = windowName
            self.renameRevision = renameRevision
        }
    }

    package struct ResumedPane: Equatable, Sendable {
        package let pane: WorkspacePaneIdentity
        package let title: String?
        package var windowTitleApplied = true
        package var previousWindowName: String?
        package var windowBaseline: WindowBaseline?

        package init(
            pane: WorkspacePaneIdentity,
            title: String?,
            windowTitleApplied: Bool = true,
            previousWindowName: String? = nil,
            windowBaseline: WindowBaseline? = nil
        ) {
            self.pane = pane
            self.title = title
            self.windowTitleApplied = windowTitleApplied
            self.previousWindowName = previousWindowName
            self.windowBaseline = windowBaseline
        }
    }

    package struct PendingTitleSync: Codable, Equatable, Sendable {
        package let intentID: UUID
        package let pluginID: String
        package let conversationID: String
        package var title: String
        package var restoreWindowFrom: String?
        package var windowID: UUID?
    }

    package struct ResumedTitleSync: Equatable, Sendable {
        package let intentID: UUID
        package let paneID: String
        package let workspacePane: WorkspacePaneIdentity
        package let pluginID: String
        package let runtimeID: String
        package let conversationID: String
        package let title: String
        package var restoreWindowFrom: String?
        package var restoreWindowBaseline: WindowBaseline?
    }

    private let file: URL
    private let paneExists: @Sendable (AgentID) async throws -> Bool
    private let launch: @Sendable (UUID, AgentID, AgentResumeDescriptor, String?) async throws -> WorkspacePaneIdentity
    private let locate: @Sendable (UUID) async throws -> WorkspacePaneIdentity?
    private let inspect: @Sendable (WorkspacePaneIdentity, AgentResumeDescriptor) async throws -> AgentWorkflowInstance?
    private let recoverDescriptor: @Sendable (AgentID, AgentSessionIdentity?) async throws -> AgentResumeDescriptor?
    private let resumeExisting: @Sendable (UUID, AgentID, AgentResumeDescriptor, String?, WindowBaseline?) async throws -> ResumedPane
    private let resolveTitle: @Sendable (AgentID, String?) async throws -> String?
    private let currentWindowBaseline: @Sendable (AgentID) async -> WindowBaseline?
    private let livePaneIdentity: (@Sendable (AgentID, String) async -> WorkspacePaneIdentity?)?
    private let onResumedTitleSync: @Sendable (ResumedTitleSync) -> Void
    private var busy = Set<AgentID>()
    private var launching = Set<AgentID>()
    /// Process-local baselines keyed by intent ID; intentionally not persisted so
    /// in-memory rename revisions are never compared across Host restarts.
    private var inPlaceBaselines: [UUID: WindowBaseline] = [:]

    package init(
        file: URL,
        paneExists: @escaping @Sendable (AgentID) async throws -> Bool,
        launch: @escaping @Sendable (UUID, AgentID, AgentResumeDescriptor, String?) async throws -> WorkspacePaneIdentity,
        locate: @escaping @Sendable (UUID) async throws -> WorkspacePaneIdentity?,
        inspect: @escaping @Sendable (WorkspacePaneIdentity, AgentResumeDescriptor) async throws -> AgentWorkflowInstance?,
        recoverDescriptor: @escaping @Sendable (AgentID, AgentSessionIdentity?) async throws -> AgentResumeDescriptor? = { _, _ in nil },
        resumeExisting: @escaping @Sendable (UUID, AgentID, AgentResumeDescriptor, String?, WindowBaseline?) async throws -> ResumedPane = { _, _, _, _, _ in
            throw NotLaunched(reason: "The original terminal still exists. Open it and resume the saved conversation.")
        },
        resolveTitle: @escaping @Sendable (AgentID, String?) async throws -> String? = { _, retained in
            AgentRoleRecovery.nonPlaceholderTitle(retained)
        },
        currentWindowBaseline: @escaping @Sendable (AgentID) async -> WindowBaseline? = { _ in nil },
        livePaneIdentity: (@Sendable (AgentID, String) async -> WorkspacePaneIdentity?)? = nil,
        onResumedTitleSync: @escaping @Sendable (ResumedTitleSync) -> Void = { _ in }
    ) {
        self.file = file
        self.paneExists = paneExists
        self.launch = launch
        self.locate = locate
        self.inspect = inspect
        self.recoverDescriptor = recoverDescriptor
        self.resumeExisting = resumeExisting
        self.resolveTitle = resolveTitle
        self.currentWindowBaseline = currentWindowBaseline
        self.livePaneIdentity = livePaneIdentity
        self.onResumedTitleSync = onResumedTitleSync
    }

    package init(
        file: URL,
        paneExists: @escaping @Sendable (AgentID) async throws -> Bool,
        launch: @escaping @Sendable (UUID, AgentResumeDescriptor) async throws -> WorkspacePaneIdentity,
        locate: @escaping @Sendable (UUID) async throws -> WorkspacePaneIdentity?,
        inspect: @escaping @Sendable (WorkspacePaneIdentity, AgentResumeDescriptor) async throws -> AgentWorkflowInstance?,
        recoverDescriptor: @escaping @Sendable (AgentID, AgentSessionIdentity?) async throws -> AgentResumeDescriptor? = { _, _ in nil },
        resumeExisting: @escaping @Sendable (UUID, AgentID, AgentResumeDescriptor) async throws -> WorkspacePaneIdentity = { _, _, _ in
            throw NotLaunched(reason: "The original terminal still exists. Open it and resume the saved conversation.")
        }
    ) {
        self.init(
            file: file,
            paneExists: paneExists,
            launch: { intentID, _, descriptor, _ in try await launch(intentID, descriptor) },
            locate: locate,
            inspect: inspect,
            recoverDescriptor: recoverDescriptor,
            resumeExisting: { intentID, id, descriptor, title, _ in
                try ResumedPane(pane: await resumeExisting(intentID, id, descriptor), title: title)
            }
        )
    }

    package func entry(_ id: AgentID) throws -> Entry? {
        try load().first { $0.agentID == id }
    }

    package func isClosed(_ id: AgentID) async throws -> Bool {
        try await !paneExists(id)
    }

    /// Observe an explicitly requested launch. Refresh never launches or retries input.
    package func checkPendingRestore(_ id: AgentID) async throws -> AgentWorkflowInstance? {
        guard var record = try entry(id), var intent = record.intent, intent.attempted else { return nil }
        guard busy.insert(id).inserted else { throw Starting() }
        defer { busy.remove(id) }
        guard record.invalidated != true, let descriptor = record.descriptor else {
            throw AgentWorkflowError(record.issue ?? "The saved conversation changed during recovery. Check its terminal.")
        }
        if intent.pane == nil {
            intent.pane = try await locate(intent.id)
            guard try entry(id) == record else { throw AgentWorkflowError("The recovery request changed. Check its terminal.") }
            record.intent = intent
            try save(record)
        }
        return try await verifyRestore(id, intent: intent, descriptor: descriptor)
    }

    package func captureSnapshot(
        _ id: AgentID,
        pane: WorkspaceRecoveryPane,
        state: PaneState?,
        detected: TmuxService.DetectedAgentPane?,
        scanAvailable: Bool,
        windowName: String? = nil,
        runtimeID: @Sendable (String) -> String?
    ) async throws {
        let retained = try entry(id)
        var prior = pane
        prior.agent = retained?.descriptor ?? pane.agent
        prior.agentIdentity = retained?.identity ?? pane.agentIdentity
        let replaced = state.map {
            WorkspaceAgentCapture.invalidation(prior, state: $0, detected: detected, scanAvailable: scanAvailable, runtimeID: runtimeID) == .replaced
        } ?? false
        let verified = pane.agentIdentity != nil && pane.savedAgentIdentityInvalidated != true
        // The managed in-place launch is expected to change processes. Its
        // intent remains until the exact native conversation is verified.
        let resuming = retained?.intent?.inPlace == true && retained?.intent?.attempted == true
        let capturedWindowName = Self.nonPlaceholderTitle(windowName) ?? Self.nonPlaceholderTitle(state?.windowName)
        try capture(
            id,
            descriptor: pane.agent,
            identity: pane.agentIdentity,
            windowName: capturedWindowName,
            invalidated: ((replaced && !resuming) || retained?.invalidated == true) && !verified
        )
        if
            verified, let identity = pane.agentIdentity, let state, let detected,
            let workspacePane = state.workspaceIdentity, workspacePane.paneID == id.paneID,
            identity.current(in: state, detected: detected, runtimeID: runtimeID(identity.processID)) != nil {
            let current = try entry(id)
            let hasPendingConfirmation = current?.invalidated != true && (
                (current?.intent?.inPlace == true && current?.intent?.attempted == true)
                    || current?.pendingTitleSync != nil
            )
            guard hasPendingConfirmation else { return }
            let resolvedWorkspacePane: WorkspacePaneIdentity
            if let livePaneIdentity {
                guard
                    let live = await livePaneIdentity(id, state.paneId),
                    live.isSamePane(as: workspacePane),
                    live.paneID == id.paneID else {
                    // Live window membership could not be verified; retain pending
                    // recovery state rather than consuming it with a stale cached window.
                    return
                }
                resolvedWorkspacePane = live
            } else {
                resolvedWorkspacePane = workspacePane
            }
            guard identity.current(in: state, detected: detected, runtimeID: runtimeID(identity.processID)) != nil else {
                return
            }
            if
                let latest = try entry(id),
                let intent = latest.intent, intent.inPlace == true, intent.attempted == true,
                let knownWindowID = intent.pane?.windowID ?? inPlaceBaselines[intent.id]?.windowID,
                resolvedWorkspacePane.windowID != knownWindowID {
                return
            }
            if
                let latest = try entry(id),
                let pendingWindowID = latest.pendingTitleSync?.windowID,
                resolvedWorkspacePane.windowID != pendingWindowID {
                return
            }
            try confirmInPlaceResume(
                id,
                paneID: state.paneId,
                workspacePane: resolvedWorkspacePane,
                pluginID: identity.source.pluginID,
                runtimeID: identity.runtimeID,
                conversationID: identity.source.sessionID,
                allowImmediateSync: !launching.contains(id)
            )
        }
    }

    /// Called only with a freshly inspected runtime, never a cached role binding.
    package func confirmResume(_ live: AgentWorkflowInstance) throws {
        try confirmInPlaceResume(
            live.agentID,
            paneID: live.paneID,
            workspacePane: live.workspacePane,
            pluginID: live.pluginID,
            runtimeID: live.processRuntimeID,
            conversationID: live.conversationID,
            allowImmediateSync: !launching.contains(live.agentID)
        )
    }

    private func confirmInPlaceResume(
        _ id: AgentID,
        paneID: String?,
        workspacePane: WorkspacePaneIdentity?,
        pluginID: String,
        runtimeID: String?,
        conversationID: String,
        allowImmediateSync: Bool
    ) throws {
        guard var record = try entry(id), record.invalidated != true else { return }
        var syncToEmit: ResumedTitleSync?
        var changed = false

        if
            let intent = record.intent, intent.inPlace == true, intent.attempted == true,
            record.descriptor?.pluginID == pluginID, record.descriptor?.sessionID == conversationID {
            record.intent = nil
            changed = true
            let restoreWindowFrom = intent.windowTitleApplied == true ? nil : intent.previousWindowName
            if intent.titleSyncDone != true, let title = Self.normalizedRoleTitle(intent.title) {
                if allowImmediateSync, let paneID, let workspacePane, let runtimeID, !runtimeID.isEmpty {
                    record.pendingTitleSync = nil
                    let baseline = inPlaceBaselines.removeValue(forKey: intent.id)
                    syncToEmit = ResumedTitleSync(
                        intentID: intent.id,
                        paneID: paneID,
                        workspacePane: workspacePane,
                        pluginID: pluginID,
                        runtimeID: runtimeID,
                        conversationID: conversationID,
                        title: title,
                        restoreWindowFrom: restoreWindowFrom,
                        restoreWindowBaseline: restoreWindowFrom == nil ? nil : baseline
                    )
                } else {
                    if restoreWindowFrom == nil {
                        inPlaceBaselines.removeValue(forKey: intent.id)
                    }
                    record.pendingTitleSync = PendingTitleSync(
                        intentID: intent.id,
                        pluginID: pluginID,
                        conversationID: conversationID,
                        title: title,
                        restoreWindowFrom: restoreWindowFrom,
                        windowID: workspacePane?.windowID
                    )
                }
            } else {
                inPlaceBaselines.removeValue(forKey: intent.id)
            }
        } else if
            allowImmediateSync,
            let pending = record.pendingTitleSync,
            pending.pluginID == pluginID, pending.conversationID == conversationID,
            let paneID, let workspacePane, let runtimeID, !runtimeID.isEmpty {
            record.pendingTitleSync = nil
            changed = true
            let baseline = inPlaceBaselines.removeValue(forKey: pending.intentID)
            if let title = Self.normalizedRoleTitle(pending.title) {
                syncToEmit = ResumedTitleSync(
                    intentID: pending.intentID,
                    paneID: paneID,
                    workspacePane: workspacePane,
                    pluginID: pluginID,
                    runtimeID: runtimeID,
                    conversationID: conversationID,
                    title: title,
                    restoreWindowFrom: pending.restoreWindowFrom,
                    restoreWindowBaseline: pending.restoreWindowFrom == nil ? nil : baseline
                )
            }
        }

        if changed {
            try save(record)
        }
        if let syncToEmit {
            onResumedTitleSync(syncToEmit)
        }
    }

    /// Updates the process-local window baseline once an in-place move has
    /// assigned a new window without recording launch evidence on disk.
    package func updateInPlaceBaseline(_ id: AgentID, intentID: UUID, baseline: WindowBaseline) {
        guard
            let record = try? entry(id),
            record.invalidated != true,
            record.intent?.id == intentID,
            record.intent?.titleSyncDone != true else {
            return
        }
        inPlaceBaselines[intentID] = baseline
    }

    /// Persists cancellation of any in-flight or deferred automatic role title
    /// restoration for the manually renamed window so a later Host restart
    /// cannot replay the superseded title while keeping recovery verification intact.
    package func cancelPendingTitleSyncForManualRename(paneIDs: Set<UUID>, windowID: UUID?) {
        guard !paneIDs.isEmpty || windowID != nil else { return }
        do {
            var entries = try load()
            var changed = false
            for index in entries.indices {
                var record = entries[index]
                var recordChanged = false

                if let pending = record.pendingTitleSync {
                    let matchesPending: Bool = if let pendingWindowID = pending.windowID {
                        windowID != nil && pendingWindowID == windowID
                    } else {
                        paneIDs.contains(record.agentID.paneID)
                    }
                    if matchesPending {
                        inPlaceBaselines.removeValue(forKey: pending.intentID)
                        record.pendingTitleSync = nil
                        recordChanged = true
                    }
                }

                if var intent = record.intent, intent.attempted {
                    let matchesIntent: Bool = if let intentWindowID = intent.pane?.windowID {
                        windowID != nil && intentWindowID == windowID
                    } else {
                        paneIDs.contains(record.agentID.paneID)
                    }
                    if matchesIntent {
                        inPlaceBaselines.removeValue(forKey: intent.id)
                        if intent.title != nil || intent.titleSyncDone != true || intent.windowTitleApplied != true {
                            intent.title = nil
                            intent.titleSyncDone = true
                            intent.windowTitleApplied = true
                            record.intent = intent
                            recordChanged = true
                        }
                    }
                }

                if recordChanged {
                    entries[index] = record
                    changed = true
                }
            }
            if changed {
                try write(entries)
            }
        } catch {
            Logger(label: "com.jicezeng.ctrlx.orbie").warning(
                "Could not persist manual rename cancellation for role recovery: \(error.localizedDescription)"
            )
        }
    }

    package func capture(
        _ id: AgentID,
        descriptor: AgentResumeDescriptor?,
        identity: AgentSessionIdentity? = nil,
        windowName: String? = nil,
        invalidated: Bool
    ) throws {
        let cleanWindowName = Self.nonPlaceholderTitle(windowName)
        if descriptor == nil, identity == nil, !invalidated {
            guard let cleanWindowName else { return }
            var record = try entry(id) ?? Entry(agentID: id)
            guard record.invalidated != true else { return }
            if record.windowName != cleanWindowName {
                record.windowName = cleanWindowName
                try save(record)
            }
            return
        }
        var record = try entry(id) ?? Entry(agentID: id)
        if invalidated {
            if let oldIntentID = record.intent?.id {
                inPlaceBaselines.removeValue(forKey: oldIntentID)
            }
            if let oldPendingID = record.pendingTitleSync?.intentID {
                inPlaceBaselines.removeValue(forKey: oldPendingID)
            }
            record.descriptor = nil
            record.identity = nil
            record.windowName = nil
            record.pendingTitleSync = nil
            record.issue = "This tab no longer has the saved conversation. Set up a new conversation to continue."
            record.invalidated = true
        } else {
            let hadPriorConversation = record.descriptor != nil || record.identity != nil
            let sameConversation = record.descriptor?.sessionID == (descriptor?.sessionID ?? identity?.source.sessionID)
                && record.descriptor?.pluginID == (descriptor?.pluginID ?? identity?.source.pluginID)
            if !sameConversation {
                if let oldIntentID = record.intent?.id {
                    inPlaceBaselines.removeValue(forKey: oldIntentID)
                }
                if let oldPendingID = record.pendingTitleSync?.intentID {
                    inPlaceBaselines.removeValue(forKey: oldPendingID)
                }
                record.intent = nil
                record.pendingTitleSync = nil
                if hadPriorConversation || cleanWindowName != nil {
                    record.windowName = cleanWindowName
                }
            } else if let cleanWindowName {
                record.windowName = cleanWindowName
            }
            record.descriptor = descriptor ?? (sameConversation ? record.descriptor : nil)
            record.identity = identity
            record.issue = nil
            record.invalidated = nil
        }
        try save(record)
    }

    package func restore(_ id: AgentID) async throws -> AgentWorkflowInstance {
        guard busy.insert(id).inserted else { throw AgentWorkflowError("Recovery is already being checked.") }
        defer { busy.remove(id) }
        let exists = try await paneExists(id)
        // Capture window identity, title and rename revision before awaiting
        // native history recovery so manual renames saved during descriptor
        // reconstruction are never mistaken for the pre-restore baseline.
        let initialBaseline = exists ? await currentWindowBaseline(id) : nil
        let original = try entry(id)
        var record = original ?? Entry(agentID: id)
        guard record.invalidated != true else {
            throw AgentWorkflowError(record.issue ?? "The saved conversation was replaced. Check its terminal or set up a new conversation.")
        }
        if record.descriptor == nil {
            let descriptor = try await recoverDescriptor(id, record.identity)
            // A capture can replace the association while native history is read.
            guard try entry(id) == original else {
                throw AgentWorkflowError("The saved conversation changed while checking recovery. Refresh and try again.")
            }
            record.descriptor = descriptor
            record.issue = nil
            try save(record)
        }
        guard let descriptor = record.descriptor else {
            throw AgentWorkflowError("No verified native conversation was retained. Set up a new conversation to continue. Your saved files and messages are kept.")
        }
        if record.intent == nil {
            record.intent = Intent(id: UUID(), inPlace: exists)
            try save(record)
        }
        guard var intent = record.intent else { throw AgentWorkflowError("Recovery intent was not saved.") }
        if intent.pane == nil {
            intent.pane = try await locate(intent.id)
        }
        if intent.pane == nil, !intent.attempted {
            let baseline = initialBaseline
            let previousWindowName = baseline?.windowName
            let retainedForResolution = Self.nonPlaceholderTitle(previousWindowName) ?? record.windowName
            let resolvedTitle = (try? await resolveTitle(id, retainedForResolution)).flatMap(Self.normalizedRoleTitle)
                ?? Self.normalizedRoleTitle(intent.title)
            guard try entry(id) == record else { throw AgentWorkflowError("The saved conversation changed. Refresh before resuming.") }
            if let oldPendingID = record.pendingTitleSync?.intentID {
                inPlaceBaselines.removeValue(forKey: oldPendingID)
            }
            intent.inPlace = exists
            intent.attempted = true
            intent.title = resolvedTitle
            intent.titleSyncDone = nil
            intent.previousWindowName = previousWindowName
            intent.windowTitleApplied = exists ? false : true
            record.intent = intent
            record.pendingTitleSync = nil
            if let baseline {
                inPlaceBaselines[intent.id] = baseline
            } else {
                inPlaceBaselines.removeValue(forKey: intent.id)
            }
            try save(record)
            // Persist uncertainty before entering a launch which may lose its reply.
            launching.insert(id)
            defer { launching.remove(id) }
            do {
                if intent.inPlace == true {
                    let resumed = try await resumeExisting(intent.id, id, descriptor, resolvedTitle, baseline)
                    intent.pane = resumed.pane
                    intent.title = Self.normalizedRoleTitle(resumed.title)
                    intent.windowTitleApplied = resumed.windowTitleApplied
                    if intent.previousWindowName == nil {
                        intent.previousWindowName = resumed.previousWindowName
                    }
                    if let resumedBaseline = resumed.windowBaseline {
                        inPlaceBaselines[intent.id] = resumedBaseline
                    }
                } else {
                    intent.pane = try await launch(intent.id, id, descriptor, resolvedTitle)
                }
            } catch let error as NotLaunched {
                inPlaceBaselines.removeValue(forKey: intent.id)
                if var latest = try entry(id), latest.intent?.id == intent.id {
                    latest.intent?.attempted = false
                    latest.intent?.titleSyncDone = nil
                    try save(latest)
                }
                throw AgentWorkflowError(error.reason)
            }
        }
        guard
            let current = try entry(id), current.invalidated != true,
            current.descriptor?.sessionID == descriptor.sessionID, current.descriptor?.pluginID == descriptor.pluginID else {
            throw AgentWorkflowError("The conversation changed during recovery. Check its terminal.")
        }
        record = current
        if record.intent?.id == intent.id {
            if record.intent?.titleSyncDone == true {
                intent.title = nil
                intent.titleSyncDone = true
                intent.windowTitleApplied = true
            }
            record.intent = intent
            if intent.windowTitleApplied == true || Self.normalizedRoleTitle(intent.title) == nil {
                inPlaceBaselines.removeValue(forKey: intent.id)
            }
            try save(record)
        } else if intent.inPlace == true, record.intent == nil {
            // A concurrent live capture already settled this intent.
            // Keep it cleared and carry the final effective title into pendingTitleSync.
            if record.pendingTitleSync?.intentID == intent.id {
                if let effectiveTitle = Self.normalizedRoleTitle(intent.title) {
                    record.pendingTitleSync?.title = effectiveTitle
                    record.pendingTitleSync?.restoreWindowFrom = intent.windowTitleApplied == true ? nil : intent.previousWindowName
                    if intent.windowTitleApplied == true {
                        inPlaceBaselines.removeValue(forKey: intent.id)
                    }
                } else {
                    record.pendingTitleSync = nil
                    inPlaceBaselines.removeValue(forKey: intent.id)
                }
                try save(record)
            } else {
                inPlaceBaselines.removeValue(forKey: intent.id)
            }
        } else {
            throw AgentWorkflowError("The recovery request changed. Check its terminal.")
        }
        // A concurrent live capture may already have settled this intent.
        // Keep it cleared even if this call's inspection is still inconclusive.
        return try await verifyRestore(id, intent: intent, descriptor: descriptor)
    }

    private func verifyRestore(_ id: AgentID, intent: Intent, descriptor: AgentResumeDescriptor) async throws -> AgentWorkflowInstance {
        guard let pane = intent.pane else {
            throw AgentWorkflowError("Recovery creation could not be confirmed. Check the terminal list; no second tab was created.")
        }
        guard (pane.paneID == id.paneID) == (intent.inPlace == true) else { throw AgentWorkflowError("The recovery terminal identity does not match the requested destination.") }
        guard let live = try await inspect(pane, descriptor), !live.conversationID.isEmpty else { throw Starting() }
        guard
            live.hostID == id.hostID,
            live.workspacePane.isSamePane(as: pane), live.pluginID == descriptor.pluginID,
            live.conversationID == descriptor.sessionID else {
            throw AgentWorkflowError("The recovery terminal is running a different conversation. Check the terminal tab.")
        }
        guard
            var latest = try entry(id), latest.invalidated != true,
            latest.descriptor?.sessionID == live.conversationID, latest.descriptor?.pluginID == live.pluginID,
            latest.intent?.id == intent.id || (intent.inPlace == true && latest.intent == nil) else {
            throw AgentWorkflowError("The saved conversation changed during recovery. Check its terminal.")
        }
        if intent.inPlace == true {
            // A later normal exit may be explicitly resumed again in this pane.
            try confirmResume(live)
        } else if latest.intent?.titleSyncDone != true, let title = Self.normalizedRoleTitle(latest.intent?.title ?? intent.title) {
            latest.intent?.titleSyncDone = true
            try save(latest)
            onResumedTitleSync(ResumedTitleSync(
                intentID: intent.id,
                paneID: live.paneID,
                workspacePane: live.workspacePane,
                pluginID: live.pluginID,
                runtimeID: live.processRuntimeID,
                conversationID: live.conversationID,
                title: title
            ))
        }
        return live
    }

    package nonisolated static func normalizedRoleTitle(_ raw: String?) -> String? {
        guard
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            AgentTabRenameInput.validTitle(trimmed) else { return nil }
        return trimmed
    }

    package nonisolated static func nonPlaceholderTitle(_ raw: String?) -> String? {
        guard let title = normalizedRoleTitle(raw) else { return nil }
        if title == "Resume" || TmuxService.knownShells.contains(title) {
            return nil
        }
        return title
    }

    package nonisolated static func bindingWindowName(_ displayName: String?) -> String? {
        guard let displayName else { return nil }
        let raw: String
        if let range = displayName.range(of: " · ") {
            raw = String(displayName[range.upperBound...])
        } else {
            raw = displayName
        }
        return normalizedRoleTitle(raw)
    }

    package nonisolated static func titleForSavedRole(
        _ id: AgentID,
        retainedWindowName: String? = nil,
        main: OrbieRecord,
        orbiters: OrbiterIndex
    ) -> String? {
        guard main.hostID == id.hostID, orbiters.hostID == id.hostID else { return nil }
        if let orbiter = orbiters.agents.first(where: { $0.agentID == id }) {
            if
                let bot = orbiter.bot,
                !bot.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let botTitle = normalizedRoleTitle(bot.displayName) {
                return botTitle
            }
            if let retained = nonPlaceholderTitle(retainedWindowName) {
                return retained
            }
            if let fromBinding = nonPlaceholderTitle(bindingWindowName(orbiter.binding?.displayName)) {
                return fromBinding
            }
            if let fromCreation = normalizedRoleTitle(orbiter.creation?.title) {
                return fromCreation
            }
            if main.target?.agentID == id {
                return nonPlaceholderTitle(bindingWindowName(main.binding?.displayName)) ?? "Orbie"
            }
            return nil
        }
        if main.target?.agentID == id {
            if let retained = nonPlaceholderTitle(retainedWindowName) {
                return retained
            }
            if let fromBinding = nonPlaceholderTitle(bindingWindowName(main.binding?.displayName)) {
                return fromBinding
            }
            return "Orbie"
        }
        return nil
    }

    package static func descriptorForSavedRole(
        _ id: AgentID, identity: AgentSessionIdentity?, main: OrbieRecord, orbiters: OrbiterIndex,
        core: @Sendable (String) async -> (any AgentSessionResuming)?
    ) async throws -> AgentResumeDescriptor? {
        guard main.hostID == id.hostID, orbiters.hostID == id.hostID else { throw AgentWorkflowError("This Agent belongs to another Host.") }
        let orbiter = orbiters.agents.first { $0.agentID == id }
        guard main.target?.agentID == id || orbiter != nil else { throw AgentWorkflowError("This Agent is no longer associated with Orbie.") }
        let binding = main.target?.agentID == id ? main.binding : orbiter?.binding
        let source = identity?.source
        guard source == nil || source?.workspaceIdentity?.paneID == id.paneID else { throw AgentWorkflowError("The saved conversation belongs to a different terminal.") }
        guard binding == nil || binding?.agentID == id else { throw AgentWorkflowError("The saved role binding belongs to a different Agent.") }
        guard
            let pluginID = source?.pluginID ?? binding?.pluginID,
            let conversation = source?.sessionID ?? binding?.conversationID, !conversation.isEmpty,
            let directory = source?.workingDirectory ?? binding?.workingDirectory,
            !directory.isEmpty else { return nil }
        guard let provider = await core(pluginID) else { throw AgentWorkflowError("The saved Agent plugin is disabled or unavailable. Enable it before resuming.") }
        let saved = try await provider.recoveryDescriptor(sessionID: conversation, projectPath: directory, invocation: nil)
        let providerID = main.target?.agentID == id
            ? (main.creation?.pluginID == pluginID ? main.creation?.providerID : nil)
            : (orbiter?.creation?.pluginID == pluginID ? orbiter?.creation?.providerID : nil)
        return AgentResumeDescriptor(
            pluginID: saved.pluginID,
            sessionID: saved.sessionID,
            projectPath: saved.projectPath,
            configurationRoot: saved.configurationRoot,
            usesDefaultConfiguration: saved.usesDefaultConfiguration,
            executable: saved.executable,
            cliVersion: saved.cliVersion,
            sourceProcessVersion: saved.sourceProcessVersion,
            arguments: saved.arguments,
            automaticResumeUnavailableReason: saved.automaticResumeUnavailableReason,
            providerID: providerID
        )
    }

    private func load() throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([Entry].self, from: Data(contentsOf: file))
    }

    private func save(_ entry: Entry) throws {
        var entries = try load()
        if let i = entries.firstIndex(where: { $0.agentID == entry.agentID }) {
            guard entries[i] != entry else { return }
            entries[i] = entry
        } else {
            entries.append(entry)
        }
        try write(entries)
    }

    private func write(_ entries: [Entry]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(entries).write(to: file, options: .atomic)
    }
}

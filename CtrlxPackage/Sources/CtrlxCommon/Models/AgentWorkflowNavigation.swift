import CtrlxNetworking
import Observation
import SwiftUI

/// Shared cross-entry store for unconfirmed workflow start requests and their
/// resolved request IDs. Sibling navigation stacks (such as iOS main Workflows
/// tab + per-Agent sheet, or Mac main window + standalone window + Agent popover)
/// share one store so an unconfirmed start cannot be duplicated, overwritten, or
/// re-written by an unmounting stale view after confirmation.
@MainActor
@Observable
final public class AgentWorkflowUnconfirmedStartStore {
    public enum StartClaimResult: Equatable {
        case claimed
        case conflict(AgentWorkflowNavigation.StoredStartDraft)
        case alreadyResolved
        case alreadyInFlight
    }

    public private(set) var unconfirmedDrafts: [AgentWorkflowNavigation.StartDraftKey: AgentWorkflowNavigation.StoredStartDraft] = [:]
    public private(set) var inFlightRequestIDs: [AgentWorkflowNavigation.StartDraftKey: UUID] = [:]
    public private(set) var resolvedRequestIDs: Set<UUID> = []
    public private(set) var discardedAttachmentIDs: Set<UUID> = []
    public private(set) var unconfirmedVersion = 0
    public private(set) var resolvedVersion = 0
    public private(set) var discardedAttachmentsVersion = 0

    public init() { }

    public func draft(for key: AgentWorkflowNavigation.StartDraftKey) -> AgentWorkflowNavigation.StoredStartDraft? {
        unconfirmedDrafts[key]
    }

    public func isResolved(_ requestID: UUID) -> Bool {
        resolvedRequestIDs.contains(requestID)
    }

    public func isInFlight(for key: AgentWorkflowNavigation.StartDraftKey) -> Bool {
        inFlightRequestIDs[key] != nil
    }

    @discardableResult
    public func store(
        _ draft: AgentWorkflowNavigation.StoredStartDraft,
        for key: AgentWorkflowNavigation.StartDraftKey
    ) -> Bool {
        claimStart(draft, for: key) == .claimed
    }

    /// Atomically verifies and claims `key` for `draft`'s `requestID` before sending.
    /// Prevents a second already-mounted window from minting or transmitting a conflicting
    /// start request while another request for the same configuration is pending or in flight.
    public func claimStart(
        _ draft: AgentWorkflowNavigation.StoredStartDraft,
        for key: AgentWorkflowNavigation.StartDraftKey
    ) -> StartClaimResult {
        guard let requestID = draft.pendingStartRequestID else { return .alreadyResolved }
        if resolvedRequestIDs.contains(requestID) {
            return .alreadyResolved
        }
        if let existing = unconfirmedDrafts[key], existing.pendingStartRequestID != requestID {
            return .conflict(existing)
        }
        if let activeRequestID = inFlightRequestIDs[key], activeRequestID != requestID {
            if let existing = unconfirmedDrafts[key] {
                return .conflict(existing)
            }
            return .alreadyInFlight
        }
        unconfirmedDrafts[key] = draft
        unconfirmedVersion &+= 1
        return .claimed
    }

    public func beginInFlightStart(
        requestID: UUID,
        for key: AgentWorkflowNavigation.StartDraftKey
    ) -> StartClaimResult {
        if resolvedRequestIDs.contains(requestID) {
            return .alreadyResolved
        }
        if let existing = unconfirmedDrafts[key], existing.pendingStartRequestID != requestID {
            return .conflict(existing)
        }
        if inFlightRequestIDs[key] != nil {
            return .alreadyInFlight
        }
        inFlightRequestIDs[key] = requestID
        return .claimed
    }

    public func endInFlightStart(requestID: UUID, for key: AgentWorkflowNavigation.StartDraftKey) {
        if inFlightRequestIDs[key] == requestID {
            inFlightRequestIDs.removeValue(forKey: key)
        }
    }

    public func markResolved(requestID: UUID, for key: AgentWorkflowNavigation.StartDraftKey) {
        resolvedRequestIDs.insert(requestID)
        if inFlightRequestIDs[key] == requestID {
            inFlightRequestIDs.removeValue(forKey: key)
        }
        if unconfirmedDrafts[key]?.pendingStartRequestID == requestID {
            unconfirmedDrafts.removeValue(forKey: key)
            unconfirmedVersion &+= 1
        }
        resolvedVersion &+= 1
    }

    public func markAttachmentsDiscarded(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        discardedAttachmentIDs.formUnion(ids)
        discardedAttachmentsVersion &+= 1
    }

    public func remove(for key: AgentWorkflowNavigation.StartDraftKey, matching requestID: UUID) {
        if unconfirmedDrafts[key]?.pendingStartRequestID == requestID {
            unconfirmedDrafts.removeValue(forKey: key)
            unconfirmedVersion &+= 1
        }
    }
}

/// Client-owned navigation. Execution and membership still come from the Host.
@MainActor
@Observable
final public class AgentWorkflowNavigation {
    public enum Destination: Hashable {
        case host(String)
        case configuration(route: String, hostID: UUID, id: UUID)
        case run(route: String, hostID: UUID, id: UUID)
        case agent(route: String, pane: WorkspacePaneIdentity)

        public var route: String {
            switch self {
            case let .host(route),
                 let .configuration(route, _, _),
                 let .run(route, _, _),
                 let .agent(route, _): route
            }
        }
    }

    public enum ConfigurationPresentation: Hashable {
        case quickStart
        case details
    }

    public struct StartDraftKey: Hashable, Sendable {
        public let route: String
        public let hostID: UUID
        public let definitionID: UUID

        public init(route: String, hostID: UUID, definitionID: UUID) {
            self.route = route
            self.hostID = hostID
            self.definitionID = definitionID
        }
    }

    public struct TaskFocusRequest: Equatable, Sendable {
        public let id: Int
        public let key: StartDraftKey

        public init(id: Int, key: StartDraftKey) {
            self.id = id
            self.key = key
        }
    }

    public struct StoredStartDraft: Equatable {
        public var input: AgentWorkflowInput
        public var taskInputModified: Bool
        public var attachments: [UUID: AgentWorkflowAttachment]
        public var importedIDs: Set<UUID>
        public var roleTargets: [UUID: AgentWorkflowTarget]?
        public var roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]?
        public var modifiedRoleIDs: Set<UUID>
        public var unfilledRoleIDs: Set<UUID>
        public var selectedRoomID: String?
        public var roomFillNotice: String?
        public var roomFillUnavailableEngineNotice: String?
        public var expiresAt: Date
        public var expiresAtModified: Bool
        public var pendingStart: ManageAgentWorkflows.Operation?

        public init(
            input: AgentWorkflowInput,
            taskInputModified: Bool = true,
            attachments: [UUID: AgentWorkflowAttachment],
            importedIDs: Set<UUID>,
            roleTargets: [UUID: AgentWorkflowTarget]?,
            roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]?,
            modifiedRoleIDs: Set<UUID>,
            unfilledRoleIDs: Set<UUID>,
            selectedRoomID: String?,
            roomFillNotice: String?,
            roomFillUnavailableEngineNotice: String?,
            expiresAt: Date,
            expiresAtModified: Bool = false,
            pendingStart: ManageAgentWorkflows.Operation?
        ) {
            self.input = input
            self.taskInputModified = taskInputModified
            self.attachments = attachments
            self.importedIDs = importedIDs
            self.roleTargets = roleTargets
            self.roleLaunchSpecs = roleLaunchSpecs
            self.modifiedRoleIDs = modifiedRoleIDs
            self.unfilledRoleIDs = unfilledRoleIDs
            self.selectedRoomID = selectedRoomID
            self.roomFillNotice = roomFillNotice
            self.roomFillUnavailableEngineNotice = roomFillUnavailableEngineNotice
            self.expiresAt = expiresAt
            self.expiresAtModified = expiresAtModified
            self.pendingStart = pendingStart
        }

        public var hasUnconfirmedStart: Bool {
            pendingStart != nil
        }

        public var pendingStartRequestID: UUID? {
            if case let .start(_, _, requestID, _, _, _, _, _, _, _, _) = pendingStart {
                return requestID
            }
            return nil
        }
    }

    public struct ActiveStartDraft: Equatable {
        public let route: String
        public let hostID: UUID
        public let definitionID: UUID
        public let hasUncommittedChanges: Bool
        public let hasUnconfirmedStart: Bool

        public init(
            route: String,
            hostID: UUID,
            definitionID: UUID,
            hasUncommittedChanges: Bool,
            hasUnconfirmedStart: Bool
        ) {
            self.route = route
            self.hostID = hostID
            self.definitionID = definitionID
            self.hasUncommittedChanges = hasUncommittedChanges
            self.hasUnconfirmedStart = hasUnconfirmedStart
        }

        public var key: StartDraftKey {
            StartDraftKey(route: route, hostID: hostID, definitionID: definitionID)
        }

        public var blocksNavigation: Bool {
            hasUncommittedChanges || hasUnconfirmedStart
        }
    }

    public struct PendingNavigationRequest: Equatable {
        public enum Source: Equatable {
            case userSelection
            case externalNotification
        }

        public let path: [Destination]
        public let source: Source
        public let configurationPresentation: ConfigurationPresentation?
        public let focusTaskInput: Bool
        public let externalTag: String?

        public init(
            path: [Destination],
            source: Source,
            configurationPresentation: ConfigurationPresentation? = nil,
            focusTaskInput: Bool = false,
            externalTag: String? = nil
        ) {
            self.path = path
            self.source = source
            self.configurationPresentation = configurationPresentation
            self.focusTaskInput = focusTaskInput
            self.externalTag = externalTag
        }
    }

    public let unconfirmedStartStore: AgentWorkflowUnconfirmedStartStore
    public var path: [Destination] = []
    public var isPresented = false
    public var configurationPresentation: ConfigurationPresentation = .quickStart
    public var pendingTaskFocus: TaskFocusRequest?
    private var nextTaskFocusID = 0
    public var draftResetToken = 0
    public var dismissInternalSheetsToken = 0
    public var activeInternalSheets: [UUID: Bool] = [:]
    public var startDrafts: [StartDraftKey: StoredStartDraft] = [:]
    public var activeStartDraft: ActiveStartDraft?
    public var pendingUserNavigation: PendingNavigationRequest?
    public var queuedExternalNavigation: PendingNavigationRequest?
    public var readyExternalNotificationHandoff: PendingNavigationRequest?
    public var handoffsExternalNotificationsToParent: Bool
    public var pendingStartDraftCleanup: (@MainActor () async -> Void)?
    private var pendingProtectedAction: (@MainActor () -> Void)?

    public init(
        handoffsExternalNotificationsToParent: Bool = false,
        unconfirmedStartStore: AgentWorkflowUnconfirmedStartStore = .init()
    ) {
        self.handoffsExternalNotificationsToParent = handoffsExternalNotificationsToParent
        self.unconfirmedStartStore = unconfirmedStartStore
    }

    public var hasInternalSheet: Bool {
        !activeInternalSheets.isEmpty
    }

    public var hasBlockingInternalSheet: Bool {
        activeInternalSheets.values.contains(true)
    }

    public var hasBlockingWork: Bool {
        activeStartDraft?.blocksNavigation == true || hasBlockingInternalSheet
    }

    public var resolvedStartRequestVersion: Int {
        unconfirmedStartStore.resolvedVersion
    }

    public var discardedAttachmentsVersion: Int {
        unconfirmedStartStore.discardedAttachmentsVersion
    }

    public func isStartRequestResolved(_ requestID: UUID) -> Bool {
        unconfirmedStartStore.isResolved(requestID)
    }

    public func markStartRequestResolved(_ requestID: UUID, for key: StartDraftKey) {
        unconfirmedStartStore.markResolved(requestID: requestID, for: key)
        if startDrafts[key]?.pendingStartRequestID == requestID {
            startDrafts.removeValue(forKey: key)
        }
        if activeStartDraft?.key == key, activeStartDraft?.hasUnconfirmedStart == true {
            activeStartDraft = nil
            pendingStartDraftCleanup = nil
        }
    }

    public func markAttachmentsDiscarded(_ ids: Set<UUID>) {
        unconfirmedStartStore.markAttachmentsDiscarded(ids)
    }

    public func hasUnconfirmedStart(for key: StartDraftKey) -> Bool {
        unconfirmedStartStore.draft(for: key) != nil || startDrafts[key]?.hasUnconfirmedStart == true
    }

    public func consumeReadyExternalNotificationHandoff() -> PendingNavigationRequest? {
        let request = readyExternalNotificationHandoff
        readyExternalNotificationHandoff = nil
        return request
    }

    /// Queues an opaque external interruption (for example an iOS Dashboard notification
    /// or Agent deep link) when this navigation has blocking work, or signals immediate
    /// handoff when clean.
    @discardableResult
    public func requestExternalInterruption(tag: String) -> Bool {
        let request = PendingNavigationRequest(path: [], source: .externalNotification, externalTag: tag)
        if hasBlockingWork {
            queuedExternalNavigation = request
            isPresented = true
            return false
        }
        dismissInternalSheetsToken &+= 1
        if handoffsExternalNotificationsToParent {
            readyExternalNotificationHandoff = request
        }
        return true
    }

    /// Transfers any preserved unconfirmed start drafts (for example when closing
    /// an isolated navigation that does not share `unconfirmedStartStore`) into
    /// `destination`. Conflicting records that cannot overwrite an existing request
    /// remain retained on the source instead of being dropped.
    public func transferUnconfirmedStartDrafts(to destination: AgentWorkflowNavigation) {
        guard destination.unconfirmedStartStore !== unconfirmedStartStore else { return }
        for (key, draft) in unconfirmedStartStore.unconfirmedDrafts
            where destination.unconfirmedStartStore.store(draft, for: key) {
            if let requestID = draft.pendingStartRequestID {
                unconfirmedStartStore.remove(for: key, matching: requestID)
            }
        }
    }

    public func registerInternalSheet(_ id: UUID, blocksAutoDismiss: Bool) {
        activeInternalSheets[id] = blocksAutoDismiss
    }

    public func unregisterInternalSheet(_ id: UUID) {
        activeInternalSheets.removeValue(forKey: id)
    }

    public func consumeTaskFocus(id: Int) {
        if pendingTaskFocus?.id == id {
            pendingTaskFocus = nil
        }
    }

    public func clearTaskFocus(for key: StartDraftKey? = nil) {
        if let key {
            if pendingTaskFocus?.key == key {
                pendingTaskFocus = nil
            }
        } else {
            pendingTaskFocus = nil
        }
    }

    public func storeStartDraft(_ draft: StoredStartDraft?, for key: StartDraftKey) {
        if let draft {
            if draft.hasUnconfirmedStart {
                // Shared store refuses overwriting another unconfirmed request or re-storing a resolved request.
                if unconfirmedStartStore.store(draft, for: key) {
                    startDrafts.removeValue(forKey: key)
                }
                return
            }
            // Always maintain this navigation's own local editable draft independently of
            // any other window's shared unconfirmed start.
            startDrafts[key] = draft
        } else {
            // Only clears this navigation's local editable draft. Shared unconfirmed
            // requests require a matching requestID via `markStartRequestResolved(_:for:)`.
            startDrafts.removeValue(forKey: key)
        }
    }

    public func localStartDraft(for key: StartDraftKey) -> StoredStartDraft? {
        startDrafts[key]
    }

    public func storedStartDraft(for key: StartDraftKey) -> StoredStartDraft? {
        unconfirmedStartStore.draft(for: key) ?? startDrafts[key]
    }

    private func leavesActiveDraft(
        for newPath: [Destination],
        configurationPresentation: ConfigurationPresentation? = nil
    ) -> Bool {
        guard let draft = activeStartDraft, draft.blocksNavigation else { return false }
        let draftDestination = Destination.configuration(route: draft.route, hostID: draft.hostID, id: draft.definitionID)
        if newPath.last != draftDestination {
            return true
        }
        if let configurationPresentation, configurationPresentation != .quickStart {
            return true
        }
        return false
    }

    /// Runs `action` immediately when no blocking embedded Start draft is active;
    /// otherwise prompts the user to confirm leaving/discarding the draft first.
    public func requestProtectedAction(whenReplacingDraft action: @escaping @MainActor () -> Void) {
        guard activeStartDraft?.blocksNavigation == true else {
            action()
            return
        }
        pendingProtectedAction = action
        pendingUserNavigation = PendingNavigationRequest(path: path, source: .userSelection)
    }

    public func requestNavigation(
        to newPath: [Destination],
        source: PendingNavigationRequest.Source = .userSelection,
        configurationPresentation: ConfigurationPresentation? = nil,
        focusTaskInput: Bool = false
    ) {
        let blockedByInternalSheet = source == .externalNotification && hasBlockingInternalSheet
        if leavesActiveDraft(for: newPath, configurationPresentation: configurationPresentation) || blockedByInternalSheet {
            let request = PendingNavigationRequest(
                path: newPath,
                source: source,
                configurationPresentation: configurationPresentation,
                focusTaskInput: focusTaskInput
            )
            switch source {
            case .userSelection:
                pendingProtectedAction = nil
                pendingUserNavigation = request
            case .externalNotification:
                queuedExternalNavigation = request
                isPresented = true
            }
            return
        }
        if source == .externalNotification {
            dismissInternalSheetsToken &+= 1
            if handoffsExternalNotificationsToParent {
                readyExternalNotificationHandoff = PendingNavigationRequest(
                    path: newPath,
                    source: .externalNotification,
                    configurationPresentation: configurationPresentation,
                    focusTaskInput: focusTaskInput
                )
                return
            }
        }
        applyNavigationImmediately(
            to: newPath,
            configurationPresentation: configurationPresentation,
            focusTaskInput: focusTaskInput
        )
    }

    public func applyNavigationImmediately(
        to newPath: [Destination],
        configurationPresentation: ConfigurationPresentation? = nil,
        focusTaskInput: Bool = false
    ) {
        let destinationChanged = path.last != newPath.last
        path = newPath
        if let configurationPresentation {
            self.configurationPresentation = configurationPresentation
        } else if destinationChanged {
            self.configurationPresentation = .quickStart
        }
        if focusTaskInput, case let .configuration(route, hostID, id) = newPath.last {
            nextTaskFocusID &+= 1
            pendingTaskFocus = TaskFocusRequest(
                id: nextTaskFocusID,
                key: StartDraftKey(route: route, hostID: hostID, definitionID: id)
            )
        } else if destinationChanged || self.configurationPresentation != .quickStart {
            pendingTaskFocus = nil
        }
        isPresented = true
    }

    /// Synchronously claims the pending user confirmation (and any deferred action)
    /// so SwiftUI's alert dismissal binding cannot cancel it before async cleanup runs.
    public func claimPendingUserNavigationForConfirmation() -> (request: PendingNavigationRequest, action: (@MainActor () -> Void)?)? {
        guard let request = pendingUserNavigation else { return nil }
        pendingUserNavigation = nil
        let action = pendingProtectedAction
        pendingProtectedAction = nil
        return (request, action)
    }

    public func completeConfirmedNavigation(
        _ request: PendingNavigationRequest,
        action: (@MainActor () -> Void)? = nil
    ) async {
        await discardActiveDraftAndApply(request, action: action)
    }

    public func confirmPendingUserNavigation() async {
        guard let claimed = claimPendingUserNavigationForConfirmation() else { return }
        await completeConfirmedNavigation(claimed.request, action: claimed.action)
    }

    public func cancelPendingUserNavigation() {
        pendingUserNavigation = nil
        pendingProtectedAction = nil
    }

    public func confirmQueuedExternalNavigation() async {
        guard let request = queuedExternalNavigation else { return }
        queuedExternalNavigation = nil
        if hasInternalSheet {
            dismissInternalSheetsToken &+= 1
        }
        await discardActiveDraftAndApply(request)
    }

    public func dismissQueuedExternalNavigation() {
        queuedExternalNavigation = nil
    }

    /// Applies any queued external notification jump once the active draft becomes clean
    /// (for example after the user clicks Reset/Clear without leaving).
    public func flushQueuedExternalNavigationIfClean() {
        guard let request = queuedExternalNavigation else { return }
        if activeStartDraft?.blocksNavigation != true, !hasBlockingInternalSheet {
            queuedExternalNavigation = nil
            if hasInternalSheet {
                dismissInternalSheetsToken &+= 1
            }
            if handoffsExternalNotificationsToParent, request.source == .externalNotification {
                readyExternalNotificationHandoff = request
                return
            }
            applyNavigationImmediately(
                to: request.path,
                configurationPresentation: request.configurationPresentation,
                focusTaskInput: request.focusTaskInput
            )
        }
    }

    private func discardActiveDraftAndApply(
        _ request: PendingNavigationRequest,
        action: (@MainActor () -> Void)? = nil
    ) async {
        let draft = activeStartDraft
        // Only treat this departure as leaving an unconfirmed start when THIS
        // navigation's active draft owns it; another window's shared X must not
        // prevent discarding this window's own local editable draft and images.
        let hasUnconfirmedStart = draft?.hasUnconfirmedStart == true
        let cleanup = pendingStartDraftCleanup
        pendingStartDraftCleanup = nil
        if !hasUnconfirmedStart {
            if let cleanup {
                await cleanup()
            }
            if let key = draft?.key {
                startDrafts.removeValue(forKey: key)
            }
        }
        activeStartDraft = nil
        if !hasUnconfirmedStart {
            draftResetToken &+= 1
        }
        if let action {
            action()
        } else if handoffsExternalNotificationsToParent, request.source == .externalNotification {
            readyExternalNotificationHandoff = request
        } else {
            applyNavigationImmediately(
                to: request.path,
                configurationPresentation: request.configurationPresentation,
                focusTaskInput: request.focusTaskInput
            )
        }
    }

    public func openHost(route: String, source: PendingNavigationRequest.Source = .userSelection) {
        requestNavigation(to: [.host(route)], source: source)
    }

    public func open(path: [Destination], source: PendingNavigationRequest.Source = .userSelection) {
        requestNavigation(to: path, source: source)
    }

    /// Resolves a direct host route when the choice is unambiguous (one paired
    /// host, or one connected host among several). Returns `nil` when the user
    /// should pick from the Hosts list first.
    public static func preferredHostRoute(hosts: [(route: String, isConnected: Bool)]) -> String? {
        if hosts.count == 1 {
            return hosts[0].route
        }
        let connected = hosts.filter(\.isConnected)
        if connected.count == 1 {
            return connected[0].route
        }
        return nil
    }

    public func openPreferredHost(
        hosts: [(route: String, isConnected: Bool)],
        source: PendingNavigationRequest.Source = .userSelection
    ) {
        if let route = Self.preferredHostRoute(hosts: hosts) {
            openHost(route: route, source: source)
        } else {
            requestNavigation(to: [], source: source)
        }
    }

    public func open(
        _ target: AgentWorkflowNotificationTarget,
        route: String,
        source: PendingNavigationRequest.Source = .externalNotification
    ) {
        requestNavigation(
            to: [.host(route), .run(route: route, hostID: target.hostID, id: target.runID)],
            source: source
        )
    }

    public func open(for pane: WorkspacePaneIdentity, route: String) {
        applyNavigationImmediately(to: [.host(route), .agent(route: route, pane: pane)])
    }

    func startRun(
        _ attempt: ManageAgentWorkflows.Operation, endpoint: AgentWorkflowEndpoint,
        hostID: UUID, configurationID: UUID, sourceRunID: UUID? = nil,
        fromSplitSidebar: Bool = false,
        clearsEmbeddedDraft: Bool = false
    ) async throws -> AgentWorkflowRunState {
        let originalPath = path
        let configuration = Destination.configuration(route: endpoint.id, hostID: hostID, id: configurationID)
        let sourceRun = sourceRunID.map { Destination.run(route: endpoint.id, hostID: hostID, id: $0) }
        let fromAgentList: Bool
        if case let .some(.agent(route, _)) = originalPath.last {
            fromAgentList = route == endpoint.id
        } else {
            fromAgentList = false
        }
        let attemptRequestID: UUID? = if case let .start(_, _, requestID, _, _, _, _, _, _, _, _) = attempt {
            requestID
        } else {
            nil
        }
        let startedKey = StartDraftKey(route: endpoint.id, hostID: hostID, definitionID: configurationID)
        if let attemptRequestID {
            switch unconfirmedStartStore.beginInFlightStart(requestID: attemptRequestID, for: startedKey) {
            case .claimed:
                break
            case .conflict:
                throw AgentWorkflowPreflightError("An unconfirmed start for this workflow is already pending. Retry that request instead of starting a duplicate.")
            case .alreadyResolved:
                throw AgentWorkflowPreflightError("This start request has already been resolved. Review and start again if needed.")
            case .alreadyInFlight:
                throw AgentWorkflowPreflightError("A start request for this workflow is already in progress.")
            }
        }
        defer {
            if let attemptRequestID {
                unconfirmedStartStore.endInFlightStart(requestID: attemptRequestID, for: startedKey)
            }
        }
        let command: ManageAgentWorkflows
        do {
            command = try endpoint.prepareCommand(attempt, hostID: hostID)
        } catch {
            throw AgentWorkflowPreflightError(error.localizedDescription)
        }
        let response = try await endpoint.sendPreparedCommand(command, hostID: hostID)
        guard let run = response.run else {
            if let rejection = response.startRejection {
                throw rejection
            }
            throw AgentWorkflowError("The Host did not confirm the workflow. Retry to check this request.")
        }
        // Mark this requestID resolved across all sibling navigations so an
        // unmounting embedded view can never re-write a confirmed Retry back
        // into the store, while preserving any unrelated unconfirmed request
        // for the same configuration.
        if let attemptRequestID {
            markStartRequestResolved(attemptRequestID, for: startedKey)
        }
        let storedDraft = storedStartDraft(for: startedKey)
        if storedDraft?.hasUnconfirmedStart != true, clearsEmbeddedDraft {
            startDrafts.removeValue(forKey: startedKey)
            if activeStartDraft?.key == startedKey {
                activeStartDraft = nil
                pendingStartDraftCleanup = nil
            }
        }
        // The Host start can succeed after the operator leaves its configuration.
        if !Task.isCancelled, path == originalPath {
            let destination = Destination.run(route: endpoint.id, hostID: hostID, id: run.summary.id)
            let targetPath: [Destination]?
            if fromSplitSidebar {
                targetPath = [.host(endpoint.id), destination]
            } else if let sourceRun, originalPath.last == sourceRun {
                var replaced = originalPath
                replaced[replaced.count - 1] = destination
                targetPath = replaced
            } else if originalPath.isEmpty {
                targetPath = [.host(endpoint.id), destination]
            } else if originalPath.last == configuration || originalPath.last == .host(endpoint.id) || fromAgentList {
                targetPath = originalPath + [destination]
            } else {
                targetPath = nil
            }
            if let targetPath {
                if leavesActiveDraft(for: targetPath) {
                    queuedExternalNavigation = PendingNavigationRequest(
                        path: targetPath,
                        source: .externalNotification
                    )
                } else {
                    path = targetPath
                }
            }
        }
        return run
    }
}

/// Cross-platform pure state coordinator for iOS root `Rooms` / `Workflows` tab
/// routing, per-Agent Workflows sheet transitions, notifications, and deep links.
public enum IOSRootTab: Hashable, Sendable {
    case rooms
    case workflows
}

@MainActor
public enum IOSWorkflowTabRouting {
    /// Ensures the Workflows tab path has a resolved Host when entering directly
    /// without an explicit path, preserving any existing path or active draft.
    public static func syncHostForDirectTabEntry(
        navigation: AgentWorkflowNavigation,
        hosts: [(route: String, isConnected: Bool)]
    ) {
        guard navigation.path.isEmpty, navigation.activeStartDraft?.blocksNavigation != true else { return }
        if let route = AgentWorkflowNavigation.preferredHostRoute(hosts: hosts) ?? hosts.first(where: \.isConnected)?.route ?? hosts.first?.route {
            navigation.applyNavigationImmediately(to: [.host(route)])
        }
    }

    public static func openWorkflowsDirectly(
        navigation: AgentWorkflowNavigation,
        hosts: [(route: String, isConnected: Bool)]
    ) -> IOSRootTab {
        if navigation.path.isEmpty {
            navigation.openPreferredHost(hosts: hosts, source: .userSelection)
        }
        return .workflows
    }

    public static func openWorkflowNotification(
        target: AgentWorkflowNotificationTarget,
        pairID: String,
        pairedHostIDs: Set<String>,
        navigation: AgentWorkflowNavigation
    ) -> (tab: IOSRootTab?, issue: String?) {
        guard pairedHostIDs.contains(pairID) else {
            return (nil, "This notification's Host is no longer paired.")
        }
        navigation.open(target, route: pairID, source: .externalNotification)
        return (.workflows, nil)
    }

    public static func routeWorkflowNotification(
        target: AgentWorkflowNotificationTarget,
        pairID: String,
        pairedHostIDs: Set<String>,
        mainNavigation: AgentWorkflowNavigation,
        agentSheetNavigation: AgentWorkflowNavigation
    ) -> (tab: IOSRootTab?, dismissAgentSheet: Bool, consumePending: Bool, replacesQueuedExternalAction: Bool, issue: String?) {
        guard pairedHostIDs.contains(pairID) else {
            return (nil, false, true, false, "This notification's Host is no longer paired.")
        }
        if agentSheetNavigation.isPresented {
            if agentSheetNavigation.hasBlockingWork {
                agentSheetNavigation.open(target, route: pairID, source: .externalNotification)
                return (nil, false, true, true, nil)
            }
            return (nil, true, false, true, nil)
        }
        mainNavigation.open(target, route: pairID, source: .externalNotification)
        return (.workflows, false, true, true, nil)
    }

    public enum AgentSheetHandoffResolution<ExternalAction: Equatable>: Equatable {
        case externalAction(ExternalAction)
        case workflow(AgentWorkflowNavigation.PendingNavigationRequest)
        case ignoreUnmatchedExternalTag
    }

    public static func resolveAgentSheetExternalHandoff<ExternalAction: Equatable>(
        _ handoff: AgentWorkflowNavigation.PendingNavigationRequest,
        queuedExternalAction: inout ExternalAction?
    ) -> AgentSheetHandoffResolution<ExternalAction> {
        if handoff.externalTag != nil {
            guard let queued = queuedExternalAction else {
                return .ignoreUnmatchedExternalTag
            }
            queuedExternalAction = nil
            return .externalAction(queued)
        }
        queuedExternalAction = nil
        return .workflow(handoff)
    }

    public enum AgentSheetInterruptionAction: Equatable, Sendable {
        case proceedImmediately
        case dismissCleanAgentSheet
        case queuedInBlockingAgentSheet
    }

    public static func routeNonWorkflowInterruption(
        tag: String,
        agentSheetNavigation: AgentWorkflowNavigation
    ) -> AgentSheetInterruptionAction {
        guard agentSheetNavigation.isPresented else {
            return .proceedImmediately
        }
        if agentSheetNavigation.hasBlockingWork {
            _ = agentSheetNavigation.requestExternalInterruption(tag: tag)
            return .queuedInBlockingAgentSheet
        }
        return .dismissCleanAgentSheet
    }

    public static func completeAgentSheetExternalHandoff(
        _ request: AgentWorkflowNavigation.PendingNavigationRequest,
        agentSheetNavigation: AgentWorkflowNavigation,
        mainNavigation: AgentWorkflowNavigation
    ) -> IOSRootTab {
        agentSheetNavigation.transferUnconfirmedStartDrafts(to: mainNavigation)
        mainNavigation.requestNavigation(
            to: request.path,
            source: .externalNotification,
            configurationPresentation: request.configurationPresentation,
            focusTaskInput: request.focusTaskInput
        )
        return .workflows
    }

    public static func openWorkflowHost(
        route: String,
        pairedHostIDs: Set<String>,
        navigation: AgentWorkflowNavigation
    ) -> (tab: IOSRootTab?, issue: String?) {
        guard pairedHostIDs.contains(route) else {
            return (nil, "This Host is no longer paired.")
        }
        navigation.openHost(route: route, source: .userSelection)
        return (.workflows, nil)
    }

    public static func openAgentSheet(
        sheetNavigation: AgentWorkflowNavigation,
        pane: WorkspacePaneIdentity,
        route: String
    ) {
        sheetNavigation.dismissQueuedExternalNavigation()
        sheetNavigation.readyExternalNotificationHandoff = nil
        sheetNavigation.open(for: pane, route: route)
    }

    public static func completeAgentSheetAllWorkflows(
        route: String,
        mainNavigation: AgentWorkflowNavigation
    ) -> IOSRootTab {
        mainNavigation.openHost(route: route, source: .userSelection)
        return .workflows
    }
}

private struct AgentWorkflowNavigationKey: EnvironmentKey {
    static let defaultValue: AgentWorkflowNavigation? = nil
}

private struct OpenWorkflowsWindowKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}

private struct OpenAgentWorkflowsSheetKey: EnvironmentKey {
    static let defaultValue: (@MainActor (String, WorkspacePaneIdentity) -> Void)? = nil
}

private struct WorkflowWorkspaceVisibleKey: EnvironmentKey {
    static let defaultValue = true
}

public extension EnvironmentValues {
    var agentWorkflowNavigation: AgentWorkflowNavigation? {
        get { self[AgentWorkflowNavigationKey.self] }
        set { self[AgentWorkflowNavigationKey.self] = newValue }
    }

    var openAgentWorkflowsSheet: (@MainActor (String, WorkspacePaneIdentity) -> Void)? {
        get { self[OpenAgentWorkflowsSheetKey.self] }
        set { self[OpenAgentWorkflowsSheetKey.self] = newValue }
    }

    var openWorkflowsWindow: (@MainActor () -> Void)? {
        get { self[OpenWorkflowsWindowKey.self] }
        set { self[OpenWorkflowsWindowKey.self] = newValue }
    }

    var isWorkflowWorkspaceVisible: Bool {
        get { self[WorkflowWorkspaceVisibleKey.self] }
        set { self[WorkflowWorkspaceVisibleKey.self] = newValue }
    }
}

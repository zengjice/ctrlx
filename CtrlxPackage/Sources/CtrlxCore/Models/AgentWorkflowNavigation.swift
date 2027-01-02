import CtrlxNetworking
import Foundation
import Observation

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

    public struct UnconfirmedStartKey: Hashable, Sendable {
        public let hostID: UUID
        public let definitionID: UUID

        public init(hostID: UUID, definitionID: UUID) {
            self.hostID = hostID
            self.definitionID = definitionID
        }

        public init(_ key: AgentWorkflowNavigation.StartDraftKey) {
            self.hostID = key.hostID
            self.definitionID = key.definitionID
        }
    }

    public private(set) var unconfirmedDrafts: [UnconfirmedStartKey: AgentWorkflowNavigation.StoredStartDraft] = [:]
    public private(set) var inFlightRequestIDs: [UnconfirmedStartKey: UUID] = [:]
    public private(set) var resolvedRequestIDs: Set<UUID> = []
    public private(set) var confirmedRequestIDs: Set<UUID> = []
    public private(set) var discardedAttachmentIDs: Set<UUID> = []
    public private(set) var unconfirmedVersion = 0
    public private(set) var resolvedVersion = 0
    public private(set) var discardedAttachmentsVersion = 0

    public init() { }

    public func draft(for key: AgentWorkflowNavigation.StartDraftKey) -> AgentWorkflowNavigation.StoredStartDraft? {
        draft(for: UnconfirmedStartKey(key))
    }

    public func draft(for key: UnconfirmedStartKey) -> AgentWorkflowNavigation.StoredStartDraft? {
        unconfirmedDrafts[key]
    }

    public func isResolved(_ requestID: UUID) -> Bool {
        resolvedRequestIDs.contains(requestID)
    }

    public func isConfirmed(_ requestID: UUID) -> Bool {
        confirmedRequestIDs.contains(requestID)
    }

    public func isInFlight(for key: AgentWorkflowNavigation.StartDraftKey) -> Bool {
        isInFlight(for: UnconfirmedStartKey(key))
    }

    public func isInFlight(for key: UnconfirmedStartKey) -> Bool {
        inFlightRequestIDs[key] != nil
    }

    @discardableResult
    public func store(
        _ draft: AgentWorkflowNavigation.StoredStartDraft,
        for key: AgentWorkflowNavigation.StartDraftKey
    ) -> Bool {
        store(draft, for: UnconfirmedStartKey(key))
    }

    @discardableResult
    public func store(
        _ draft: AgentWorkflowNavigation.StoredStartDraft,
        for key: UnconfirmedStartKey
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
        claimStart(draft, for: UnconfirmedStartKey(key))
    }

    public func claimStart(
        _ draft: AgentWorkflowNavigation.StoredStartDraft,
        for key: UnconfirmedStartKey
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
        beginInFlightStart(requestID: requestID, for: UnconfirmedStartKey(key))
    }

    public func beginInFlightStart(
        requestID: UUID,
        for key: UnconfirmedStartKey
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
        endInFlightStart(requestID: requestID, for: UnconfirmedStartKey(key))
    }

    public func endInFlightStart(requestID: UUID, for key: UnconfirmedStartKey) {
        if inFlightRequestIDs[key] == requestID {
            inFlightRequestIDs.removeValue(forKey: key)
        }
    }

    public func markResolved(
        requestID: UUID,
        for key: AgentWorkflowNavigation.StartDraftKey,
        confirmed: Bool = false
    ) {
        markResolved(requestID: requestID, for: UnconfirmedStartKey(key), confirmed: confirmed)
    }

    public func markResolved(
        requestID: UUID,
        for key: UnconfirmedStartKey,
        confirmed: Bool = false
    ) {
        resolvedRequestIDs.insert(requestID)
        if confirmed {
            confirmedRequestIDs.insert(requestID)
        }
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
        remove(for: UnconfirmedStartKey(key), matching: requestID)
    }

    public func remove(for key: UnconfirmedStartKey, matching requestID: UUID) {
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
        case schedule(route: String, hostID: UUID, id: UUID)
        case agent(route: String, pane: WorkspacePaneIdentity)

        public var route: String {
            switch self {
            case let .host(route),
                 let .configuration(route, _, _),
                 let .run(route, _, _),
                 let .schedule(route, _, _),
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
        public var presetOptions: AgentWorkflowPresetOptions?
        public var presetMaxRoundsText: String?
        public var startRoomID: UUID?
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
            presetOptions: AgentWorkflowPresetOptions? = nil,
            presetMaxRoundsText: String? = nil,
            startRoomID: UUID? = nil,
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
            self.presetOptions = presetOptions
            self.presetMaxRoundsText = presetMaxRoundsText
            self.startRoomID = startRoomID
            self.pendingStart = pendingStart
        }

        public var hasUnconfirmedStart: Bool {
            pendingStart != nil
        }

        public var pendingStartRequestID: UUID? {
            if case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _) = pendingStart {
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
        public let ownerID: UUID?
        public let isPromotedRemovedHostDraft: Bool
        public let pendingStartRequestID: UUID?

        public init(
            route: String,
            hostID: UUID,
            definitionID: UUID,
            hasUncommittedChanges: Bool,
            hasUnconfirmedStart: Bool,
            ownerID: UUID? = nil,
            isPromotedRemovedHostDraft: Bool = false,
            pendingStartRequestID: UUID? = nil
        ) {
            self.route = route
            self.hostID = hostID
            self.definitionID = definitionID
            self.hasUncommittedChanges = hasUncommittedChanges
            self.hasUnconfirmedStart = hasUnconfirmedStart
            self.ownerID = ownerID
            self.isPromotedRemovedHostDraft = isPromotedRemovedHostDraft
            self.pendingStartRequestID = pendingStartRequestID
        }

        public var key: StartDraftKey {
            StartDraftKey(route: route, hostID: hostID, definitionID: definitionID)
        }

        public var blocksNavigation: Bool {
            hasUncommittedChanges || hasUnconfirmedStart
        }

        public func promotedFromRemovedHost(
            ownerID: UUID,
            pendingStartRequestID: UUID? = nil
        ) -> ActiveStartDraft {
            ActiveStartDraft(
                route: route,
                hostID: hostID,
                definitionID: definitionID,
                hasUncommittedChanges: hasUncommittedChanges,
                hasUnconfirmedStart: hasUnconfirmedStart,
                ownerID: ownerID,
                isPromotedRemovedHostDraft: true,
                pendingStartRequestID: pendingStartRequestID ?? self.pendingStartRequestID
            )
        }
    }

    public struct ActiveSheetStartDraft: Equatable {
        public let draft: ActiveStartDraft
        public let stored: StoredStartDraft?

        public init(draft: ActiveStartDraft, stored: StoredStartDraft?) {
            self.draft = draft
            self.stored = stored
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
        public let isCloseDetail: Bool

        public init(
            path: [Destination],
            source: Source,
            configurationPresentation: ConfigurationPresentation? = nil,
            focusTaskInput: Bool = false,
            externalTag: String? = nil,
            isCloseDetail: Bool = false
        ) {
            self.path = path
            self.source = source
            self.configurationPresentation = configurationPresentation
            self.focusTaskInput = focusTaskInput
            self.externalTag = externalTag
            self.isCloseDetail = isCloseDetail
        }
    }

    public let unconfirmedStartStore: AgentWorkflowUnconfirmedStartStore
    public var path: [Destination] = []
    public var isPresented = false {
        didSet {
            if !isPresented {
                pendingAutoOpenActiveRun = nil
            }
        }
    }
    public var configurationPresentation: ConfigurationPresentation = .quickStart
    public var pendingTaskFocus: TaskFocusRequest?
    private var nextTaskFocusID = 0
    public var draftResetToken = 0
    public var dismissInternalSheetsToken = 0
    public private(set) var dismissedRoutesTokens: [String: Int] = [:]
    /// Incremented whenever the detail surface should come to front (new selection,
    /// re-clicking an open item, blocking draft/sheet focus, or queued notification).
    public var detailPresentationRequestToken = 0
    /// True while an approved draft discard (`discardAttachments` cleanup) is in flight.
    /// Locks form edits and blocks duplicate navigation/close actions until cleanup settles.
    public private(set) var isDiscardingActiveDraft = false
    public struct AutoOpenActiveRunToken: Equatable, Sendable {
        public let id: UUID
        public let route: String
        public let pane: WorkspacePaneIdentity

        public init(id: UUID = UUID(), route: String, pane: WorkspacePaneIdentity) {
            self.id = id
            self.route = route
            self.pane = pane
        }
    }

    /// One-shot auto-open token minted when the user taps an Agent's toolbar Workflow
    /// button. Consumed on the first `.terminal(pane)` check or cancelled immediately on
    /// any user interaction or navigation so delayed responses never hijack the panel.
    public private(set) var pendingAutoOpenActiveRun: AutoOpenActiveRunToken?
    public var activeInternalSheets: [UUID: Bool] = [:]
    private var internalSheetRoutes: [UUID: String] = [:]
    public private(set) var activeSheetStartDrafts: [UUID: ActiveSheetStartDraft] = [:]
    public private(set) var queuedRemovedHostDrafts: [ActiveSheetStartDraft] = []
    public private(set) var returnHostRouteAfterPromotedDraft: String?
    public var isRouteAvailable: (@MainActor (String) -> Bool)?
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
        (activeStartDraft.map { $0.blocksNavigation && isActiveDraftStillValid($0) } ?? false)
            || hasBlockingInternalSheet
            || isDiscardingActiveDraft
    }

    /// True when the non-modal detail panel has an active modal sheet, confirmation
    /// alert, or in-flight draft discard that must finish before sidebar actions proceed.
    public var blocksUserSidebarActions: Bool {
        hasBlockingInternalSheet || pendingUserNavigation != nil || isDiscardingActiveDraft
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

    public func isStartRequestConfirmed(_ requestID: UUID) -> Bool {
        unconfirmedStartStore.isConfirmed(requestID)
    }

    public func markStartRequestResolved(_ requestID: UUID, for key: StartDraftKey, confirmed: Bool = false) {
        unconfirmedStartStore.markResolved(requestID: requestID, for: key, confirmed: confirmed)
        if startDrafts[key]?.pendingStartRequestID == requestID {
            startDrafts.removeValue(forKey: key)
        }
        if
            let active = activeStartDraft,
            active.hostID == key.hostID,
            active.definitionID == key.definitionID,
            active.hasUnconfirmedStart,
            active.pendingStartRequestID == nil || active.pendingStartRequestID == requestID {
            activeStartDraft = nil
            pendingStartDraftCleanup = nil
        }
        pruneStaleQueuedRemovedHostDrafts()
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

    public func internalSheetDismissToken(for route: String) -> Int {
        dismissInternalSheetsToken &+ (dismissedRoutesTokens[route] ?? 0)
    }

    public func registerInternalSheet(_ id: UUID, route: String? = nil, blocksAutoDismiss: Bool) {
        activeInternalSheets[id] = blocksAutoDismiss
        if let route {
            internalSheetRoutes[id] = route
        } else {
            internalSheetRoutes.removeValue(forKey: id)
        }
    }

    public func unregisterInternalSheet(_ id: UUID, preserveSheetDraft: Bool = false) {
        activeInternalSheets.removeValue(forKey: id)
        internalSheetRoutes.removeValue(forKey: id)
        if !preserveSheetDraft {
            activeSheetStartDrafts.removeValue(forKey: id)
        }
    }

    public func registerSheetStartDraft(
        _ id: UUID,
        draft: ActiveStartDraft?,
        stored: StoredStartDraft?
    ) {
        if let draft, draft.blocksNavigation {
            activeSheetStartDrafts[id] = ActiveSheetStartDraft(draft: draft, stored: stored)
        } else {
            activeSheetStartDrafts.removeValue(forKey: id)
        }
    }

    public func unregisterSheetStartDraft(_ id: UUID) {
        activeSheetStartDrafts.removeValue(forKey: id)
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

    /// Returns the stored draft owned by `activeDraft` (shared unconfirmed record
    /// when `activeDraft.hasUnconfirmedStart` is true, otherwise this window's own
    /// local draft) so another window's unconfirmed request cannot shadow local edits
    /// or return a newer request Y's body under a stale request X.
    public func draft(for activeDraft: ActiveStartDraft) -> StoredStartDraft? {
        if activeDraft.hasUnconfirmedStart {
            guard let shared = unconfirmedStartStore.draft(for: activeDraft.key) else {
                return nil
            }
            if
                let expectedID = activeDraft.pendingStartRequestID,
                unconfirmedStartStore.isResolved(expectedID) || shared.pendingStartRequestID != expectedID {
                return nil
            }
            return shared
        }
        return startDrafts[activeDraft.key]
    }

    private func isQueuedRemovedHostDraftValid(_ entry: ActiveSheetStartDraft) -> Bool {
        guard entry.draft.hasUnconfirmedStart else { return true }
        guard let requestID = entry.draft.pendingStartRequestID ?? entry.stored?.pendingStartRequestID else {
            return false
        }
        if unconfirmedStartStore.isResolved(requestID) {
            return false
        }
        return unconfirmedStartStore.draft(for: entry.draft.key)?.pendingStartRequestID == requestID
    }

    private func isActiveDraftStillValid(_ draft: ActiveStartDraft) -> Bool {
        guard draft.hasUnconfirmedStart else { return true }
        guard let expectedID = draft.pendingStartRequestID else {
            return !draft.isPromotedRemovedHostDraft || unconfirmedStartStore.draft(for: draft.key) != nil
        }
        if unconfirmedStartStore.isResolved(expectedID) {
            return false
        }
        return unconfirmedStartStore.draft(for: draft.key)?.pendingStartRequestID == expectedID
    }

    /// Live reactive list of still-actionable queued removed-Host drafts (automatically
    /// excludes unconfirmed requests resolved or replaced in another window).
    public var validQueuedRemovedHostDrafts: [ActiveSheetStartDraft] {
        queuedRemovedHostDrafts.filter { isQueuedRemovedHostDraftValid($0) }
    }

    private func pruneStaleQueuedRemovedHostDrafts() {
        queuedRemovedHostDrafts.removeAll { !isQueuedRemovedHostDraftValid($0) }
    }

    /// True when `activeStartDraft` for `key` currently holds a promoted or handed-off
    /// removed-Host draft (from a Sheet or single-Agent popover). An unmounting embedded
    /// StartView must never overwrite or clear it, while normal remounting embedded
    /// StartViews on live Hosts seamlessly reclaim and keep syncing their own drafts.
    public func isProtectedRemovedHostDraft(for key: StartDraftKey) -> Bool {
        guard
            let active = activeStartDraft,
            active.blocksNavigation,
            active.key == key,
            active.isPromotedRemovedHostDraft else {
            return false
        }
        return true
    }

    private var canActivatePromotedRemovedHostDraft: Bool {
        activeStartDraft?.blocksNavigation != true
            && !hasBlockingInternalSheet
            && pendingUserNavigation == nil
            && !isDiscardingActiveDraft
    }

    private func hasBlockingInternalSheet(in availableRoutes: Set<String>) -> Bool {
        activeInternalSheets.contains { sheetID, blocks in
            guard blocks else { return false }
            if let route = internalSheetRoutes[sheetID] {
                return availableRoutes.contains(route)
            }
            return true
        }
    }

    private func hasOpenValidDetail(in availableRoutes: Set<String>? = nil) -> Bool {
        guard let last = path.last else { return false }
        if case .host = last {
            return false
        }
        if let availableRoutes {
            return availableRoutes.contains(last.route)
        }
        return true
    }

    private func leavesActiveDraft(
        for newPath: [Destination],
        configurationPresentation: ConfigurationPresentation? = nil
    ) -> Bool {
        guard let draft = activeStartDraft, draft.blocksNavigation, isActiveDraftStillValid(draft) else { return false }
        let draftDestination = Destination.configuration(route: draft.route, hostID: draft.hostID, id: draft.definitionID)
        if newPath.last != draftDestination {
            return true
        }
        if let configurationPresentation, configurationPresentation != .quickStart {
            return true
        }
        return false
    }

    public func bringDetailToFront() {
        detailPresentationRequestToken &+= 1
    }

    /// Runs `action` immediately when no blocking internal sheet or embedded Start draft
    /// is active; otherwise brings the active modal to front or prompts the user to confirm
    /// leaving/discarding the draft first.
    /// Pass `targetRoute` when the deferred action targets a specific Host so unpairing that
    /// Host clears the stale action, or leave `nil` for Host-independent actions such as
    /// closing the main window.
    public func requestProtectedAction(
        isCloseDetail: Bool = false,
        targetRoute: String? = nil,
        whenReplacingDraft action: @escaping @MainActor () -> Void
    ) {
        if let stale = activeStartDraft, !isActiveDraftStillValid(stale) {
            activeStartDraft = nil
            pendingStartDraftCleanup = nil
            if pendingUserNavigation != nil {
                pendingUserNavigation = nil
                pendingProtectedAction = nil
            }
        }
        if blocksUserSidebarActions {
            bringDetailToFront()
            return
        }
        guard let active = activeStartDraft, active.blocksNavigation else {
            action()
            return
        }
        pendingProtectedAction = action
        pendingUserNavigation = PendingNavigationRequest(
            path: targetRoute.map { [.host($0)] } ?? [],
            source: .userSelection,
            isCloseDetail: isCloseDetail
        )
        bringDetailToFront()
    }

    /// Requests closing the currently open detail surface while preserving the selected
    /// Host route and distinguishing close intent from switching Hosts/targets.
    /// When the active detail is clean and a removed-Host draft is queued, surfaces
    /// that draft for copy/discard instead of silently dropping it.
    public func requestCloseDetail(hostRoute: String?) {
        if canActivatePromotedRemovedHostDraft, promoteNextQueuedRemovedHostDraftIfNeeded() {
            return
        }
        let target: [Destination] = hostRoute.map { [.host($0)] } ?? []
        requestNavigation(to: target, source: .userSelection, isCloseDetail: true)
    }

    /// Returns the configuration destination for a removed Host when an active
    /// uncommitted draft or unconfirmed start must stay visible so the user can
    /// copy unsaved work and explicitly confirm discarding or closing.
    public func preservedRemovedHostDetail(availableRoutes: Set<String>) -> Destination? {
        guard
            let draft = activeStartDraft,
            draft.blocksNavigation,
            !availableRoutes.contains(draft.route),
            isActiveDraftStillValid(draft) else {
            return nil
        }
        return .configuration(route: draft.route, hostID: draft.hostID, id: draft.definitionID)
    }

    /// Reconciles Mac split/panel navigation when a paired Host disappears.
    /// Clean/non-blocking destinations for removed Hosts are cleared immediately.
    /// Active uncommitted drafts and unconfirmed starts on a removed Host — whether
    /// embedded in Quick Start or inside a Run again / Start modal sheet — remain
    /// preserved (with local-only cleanup and only removed-Host sheets dismissed) so
    /// the user never silently loses unsaved text, valid-Host sheets stay open, and
    /// host-independent confirmations (such as main-window close) are never cleared.
    public func reconcileRemovedHosts(availableRoutes: Set<String>, fallbackRoute: String?) {
        pruneStaleQueuedRemovedHostDrafts()
        var clearedStaleUnconfirmedActiveDraft = false
        if let active = activeStartDraft, !availableRoutes.contains(active.route), !isActiveDraftStillValid(active) {
            activeStartDraft = nil
            pendingStartDraftCleanup = nil
            clearedStaleUnconfirmedActiveDraft = true
            if pendingUserNavigation != nil {
                pendingUserNavigation = nil
                pendingProtectedAction = nil
            }
        }
        if let queued = queuedExternalNavigation, let route = queued.path.first?.route, !availableRoutes.contains(route) {
            queuedExternalNavigation = nil
        }

        var preservedDraft = (activeStartDraft?.blocksNavigation == true && !availableRoutes.contains(activeStartDraft?.route ?? ""))
            ? activeStartDraft
            : nil

        let hasValidBlockingSheet = hasBlockingInternalSheet(in: availableRoutes)
        let canPromoteNow = activeStartDraft?.blocksNavigation != true
            && !hasValidBlockingSheet
            && pendingUserNavigation == nil
            && !isDiscardingActiveDraft
        let pathTargetsAvailableHost = path.first.map { availableRoutes.contains($0.route) } ?? false

        if preservedDraft == nil {
            let removedSheetDrafts = activeSheetStartDrafts
                .filter { !availableRoutes.contains($0.value.draft.route) && $0.value.draft.blocksNavigation }
                .sorted { lhs, rhs in
                    if lhs.value.draft.hasUnconfirmedStart != rhs.value.draft.hasUnconfirmedStart {
                        return lhs.value.draft.hasUnconfirmedStart
                    }
                    return lhs.key.uuidString < rhs.key.uuidString
                }
            if !removedSheetDrafts.isEmpty {
                for (index, item) in removedSheetDrafts.enumerated() {
                    let (sheetID, promoted) = item
                    let ownedDraft = promoted.draft.promotedFromRemovedHost(
                        ownerID: promoted.draft.ownerID ?? sheetID,
                        pendingStartRequestID: promoted.stored?.pendingStartRequestID
                    )
                    let normalized = ActiveSheetStartDraft(draft: ownedDraft, stored: promoted.stored)
                    if ownedDraft.hasUnconfirmedStart, let stored = promoted.stored, stored.hasUnconfirmedStart {
                        _ = unconfirmedStartStore.store(stored, for: ownedDraft.key)
                    }
                    guard isQueuedRemovedHostDraftValid(normalized) else {
                        activeSheetStartDrafts.removeValue(forKey: sheetID)
                        continue
                    }
                    if index == 0, canPromoteNow {
                        preservedDraft = ownedDraft
                        activatePromotedRemovedHostDraft(normalized)
                    } else {
                        enqueueRemovedHostDraftIfUnique(normalized)
                    }
                    activeSheetStartDrafts.removeValue(forKey: sheetID)
                }
            } else if
                canPromoteNow,
                !pathTargetsAvailableHost,
                !(clearedStaleUnconfirmedActiveDraft && queuedExternalNavigation != nil),
                !queuedRemovedHostDrafts.isEmpty {
                let next = queuedRemovedHostDrafts.removeFirst()
                let ownedDraft = next.draft.promotedFromRemovedHost(
                    ownerID: next.draft.ownerID ?? UUID(),
                    pendingStartRequestID: next.stored?.pendingStartRequestID
                )
                let normalized = ActiveSheetStartDraft(draft: ownedDraft, stored: next.stored)
                if isQueuedRemovedHostDraftValid(normalized) {
                    preservedDraft = ownedDraft
                    activatePromotedRemovedHostDraft(normalized)
                }
            }
        }

        // Dismiss only sheets belonging to removed Hosts; valid-Host sheets stay open.
        var removedSheetRoutes: Set<String> = []
        for (sheetID, route) in internalSheetRoutes where !availableRoutes.contains(route) {
            activeInternalSheets.removeValue(forKey: sheetID)
            internalSheetRoutes.removeValue(forKey: sheetID)
            activeSheetStartDrafts.removeValue(forKey: sheetID)
            removedSheetRoutes.insert(route)
        }
        for (sheetID, entry) in activeSheetStartDrafts where !availableRoutes.contains(entry.draft.route) {
            activeSheetStartDrafts.removeValue(forKey: sheetID)
            removedSheetRoutes.insert(entry.draft.route)
        }
        for route in removedSheetRoutes {
            dismissedRoutesTokens[route, default: 0] &+= 1
        }

        let preservedKey = preservedDraft?.key
        let removedLocalKeys = startDrafts.keys.filter { !availableRoutes.contains($0.route) && $0 != preservedKey }
        for key in removedLocalKeys {
            startDrafts.removeValue(forKey: key)
        }

        if let pending = pendingUserNavigation, let route = pending.path.first?.route, !availableRoutes.contains(route) {
            if pending.isCloseDetail, pendingProtectedAction == nil {
                pendingUserNavigation = PendingNavigationRequest(
                    path: fallbackRoute.map { [.host($0)] } ?? [],
                    source: pending.source,
                    isCloseDetail: true
                )
            } else {
                pendingUserNavigation = nil
                pendingProtectedAction = nil
            }
        }

        if let preservedDraft {
            pendingStartDraftCleanup = nil
            let preservedDest = Destination.configuration(
                route: preservedDraft.route,
                hostID: preservedDraft.hostID,
                id: preservedDraft.definitionID
            )
            if path.last != preservedDest {
                path = [.host(preservedDraft.route), preservedDest]
            }
            return
        }

        if let draft = activeStartDraft, !availableRoutes.contains(draft.route) {
            activeStartDraft = nil
            pendingStartDraftCleanup = nil
            if !draft.hasUnconfirmedStart {
                draftResetToken &+= 1
            }
        }
        if let currentRoute = path.first?.route, !availableRoutes.contains(currentRoute) {
            let unattributed = activeInternalSheets.keys.filter { internalSheetRoutes[$0] == nil }
            if !unattributed.isEmpty {
                for id in unattributed {
                    activeInternalSheets.removeValue(forKey: id)
                }
                dismissInternalSheetsToken &+= 1
            }
            dismissedRoutesTokens[currentRoute, default: 0] &+= 1
            pendingTaskFocus = nil
            let resolvedFallback: String? = if let returnRoute = returnHostRouteAfterPromotedDraft, availableRoutes.contains(returnRoute) {
                returnRoute
            } else {
                fallbackRoute
            }
            returnHostRouteAfterPromotedDraft = nil
            if let resolvedFallback {
                path = [.host(resolvedFallback)]
            } else {
                path = []
            }
        }
        if clearedStaleUnconfirmedActiveDraft {
            flushQueuedExternalNavigationIfClean()
        }
    }

    /// Extracts and clears any blocking removed-Host drafts from an auxiliary navigation
    /// (such as a single-Agent toolbar popover whose button is about to unmount) so a
    /// surviving navigation can present them for copy/discard.
    public func extractRemovedHostDrafts(availableRoutes: Set<String>) -> [ActiveSheetStartDraft] {
        var extracted: [ActiveSheetStartDraft] = []
        var seenOwners: Set<UUID> = []

        if let active = activeStartDraft, active.blocksNavigation, !availableRoutes.contains(active.route) {
            let owner = active.ownerID ?? UUID()
            let stored = draft(for: active)
            let owned = active.promotedFromRemovedHost(
                ownerID: owner,
                pendingStartRequestID: stored?.pendingStartRequestID
            )
            if owned.hasUnconfirmedStart, let stored, stored.hasUnconfirmedStart {
                _ = unconfirmedStartStore.store(stored, for: owned.key)
            }
            let extractedEntry = ActiveSheetStartDraft(draft: owned, stored: stored)
            if isQueuedRemovedHostDraftValid(extractedEntry) {
                extracted.append(extractedEntry)
                seenOwners.insert(owner)
            }
            activeStartDraft = nil
            pendingStartDraftCleanup = nil
            if !owned.hasUnconfirmedStart {
                startDrafts.removeValue(forKey: owned.key)
            }
        }

        let removedSheets = activeSheetStartDrafts
            .filter { !availableRoutes.contains($0.value.draft.route) && $0.value.draft.blocksNavigation }
            .sorted { lhs, rhs in
                if lhs.value.draft.hasUnconfirmedStart != rhs.value.draft.hasUnconfirmedStart {
                    return lhs.value.draft.hasUnconfirmedStart
                }
                return lhs.key.uuidString < rhs.key.uuidString
            }
        var removedRoutes: Set<String> = []
        for (sheetID, entry) in removedSheets {
            let owner = entry.draft.ownerID ?? sheetID
            let owned = entry.draft.promotedFromRemovedHost(
                ownerID: owner,
                pendingStartRequestID: entry.stored?.pendingStartRequestID
            )
            if owned.hasUnconfirmedStart, let stored = entry.stored, stored.hasUnconfirmedStart {
                _ = unconfirmedStartStore.store(stored, for: owned.key)
            }
            let normalized = ActiveSheetStartDraft(draft: owned, stored: entry.stored)
            if isQueuedRemovedHostDraftValid(normalized), seenOwners.insert(owner).inserted {
                extracted.append(normalized)
            }
            activeSheetStartDrafts.removeValue(forKey: sheetID)
            activeInternalSheets.removeValue(forKey: sheetID)
            internalSheetRoutes.removeValue(forKey: sheetID)
            removedRoutes.insert(owned.route)
        }
        for route in removedRoutes {
            dismissedRoutesTokens[route, default: 0] &+= 1
        }
        return extracted
    }

    /// Adopts removed-Host drafts handed off from an auxiliary navigation (e.g. a
    /// single-Agent popover). Promotes immediately only when no blocking draft, blocking
    /// valid-Host modal sheet, pending alert, or open valid detail surface is active;
    /// otherwise queues safely so active work and open views are never destroyed.
    public func adoptPreservedRemovedHostDrafts(
        _ drafts: [ActiveSheetStartDraft],
        availableRoutes: Set<String>
    ) {
        pruneStaleQueuedRemovedHostDrafts()
        let relevant = drafts.filter { $0.draft.blocksNavigation && !availableRoutes.contains($0.draft.route) }
        guard !relevant.isEmpty else { return }
        for entry in relevant {
            let owner = entry.draft.ownerID ?? UUID()
            let owned = entry.draft.promotedFromRemovedHost(
                ownerID: owner,
                pendingStartRequestID: entry.stored?.pendingStartRequestID
            )
            let normalized = ActiveSheetStartDraft(draft: owned, stored: entry.stored)
            if owned.hasUnconfirmedStart, let stored = entry.stored, stored.hasUnconfirmedStart {
                _ = unconfirmedStartStore.store(stored, for: owned.key)
            }
            guard isQueuedRemovedHostDraftValid(normalized) else { continue }
            if activeStartDraft?.ownerID == owner || queuedRemovedHostDrafts.contains(where: { $0.draft.ownerID == owner }) {
                continue
            }
            if canActivatePromotedRemovedHostDraft, !hasOpenValidDetail(in: availableRoutes) {
                activatePromotedRemovedHostDraft(normalized)
                bringDetailToFront()
            } else {
                queuedRemovedHostDrafts.append(normalized)
            }
        }
    }

    private func enqueueRemovedHostDraftIfUnique(_ entry: ActiveSheetStartDraft) {
        if entry.draft.hasUnconfirmedStart, let stored = entry.stored, stored.hasUnconfirmedStart {
            _ = unconfirmedStartStore.store(stored, for: entry.draft.key)
        }
        guard isQueuedRemovedHostDraftValid(entry) else { return }
        if let owner = entry.draft.ownerID {
            if activeStartDraft?.ownerID == owner || queuedRemovedHostDrafts.contains(where: { $0.draft.ownerID == owner }) {
                return
            }
        }
        queuedRemovedHostDrafts.append(entry)
    }

    private func activatePromotedRemovedHostDraft(_ entry: ActiveSheetStartDraft) {
        guard isQueuedRemovedHostDraftValid(entry) else { return }
        if
            returnHostRouteAfterPromotedDraft == nil,
            activeStartDraft?.isPromotedRemovedHostDraft != true,
            let currentRoute = path.first?.route,
            currentRoute != entry.draft.route,
            isRouteAvailable?(currentRoute) != false {
            returnHostRouteAfterPromotedDraft = currentRoute
        }
        activeStartDraft = entry.draft
        pendingStartDraftCleanup = nil
        if let stored = entry.stored {
            if entry.draft.hasUnconfirmedStart, stored.hasUnconfirmedStart {
                _ = unconfirmedStartStore.store(stored, for: entry.draft.key)
            } else {
                startDrafts[entry.draft.key] = stored
            }
        }
        let preservedDest = Destination.configuration(
            route: entry.draft.route,
            hostID: entry.draft.hostID,
            id: entry.draft.definitionID
        )
        if path.last != preservedDest {
            path = [.host(entry.draft.route), preservedDest]
        }
    }

    @discardableResult
    public func promoteNextQueuedRemovedHostDraftIfNeeded() -> Bool {
        pruneStaleQueuedRemovedHostDrafts()
        guard canActivatePromotedRemovedHostDraft, !queuedRemovedHostDrafts.isEmpty else {
            return false
        }
        let next = queuedRemovedHostDrafts.removeFirst()
        activatePromotedRemovedHostDraft(next)
        bringDetailToFront()
        return true
    }

    /// Explicitly discards a preserved draft belonging to an unpaired Host (while
    /// keeping any unconfirmed start record intact in `unconfirmedStartStore` for
    /// re-pairing) and switches navigation cleanly to `fallbackRoute`.
    public func discardPreservedRemovedHostDraft(fallbackRoute: String?) async {
        guard !isDiscardingActiveDraft else { return }
        pendingUserNavigation = nil
        pendingProtectedAction = nil
        queuedExternalNavigation = nil
        let targetRoute = fallbackRoute ?? returnHostRouteAfterPromotedDraft
        let target: [Destination] = targetRoute.map { [.host($0)] } ?? []
        let request = PendingNavigationRequest(path: target, source: .userSelection, isCloseDetail: true)
        await discardActiveDraftAndApply(request)
    }

    public func requestNavigation(
        to newPath: [Destination],
        source: PendingNavigationRequest.Source = .userSelection,
        configurationPresentation: ConfigurationPresentation? = nil,
        focusTaskInput: Bool = false,
        isCloseDetail: Bool = false
    ) {
        if let stale = activeStartDraft, !isActiveDraftStillValid(stale) {
            activeStartDraft = nil
            pendingStartDraftCleanup = nil
            if pendingUserNavigation != nil {
                pendingUserNavigation = nil
                pendingProtectedAction = nil
            }
        }
        if source == .userSelection, pendingUserNavigation != nil || isDiscardingActiveDraft {
            bringDetailToFront()
            return
        }
        if source == .externalNotification, isDiscardingActiveDraft {
            queuedExternalNavigation = PendingNavigationRequest(
                path: newPath,
                source: source,
                configurationPresentation: configurationPresentation,
                focusTaskInput: focusTaskInput
            )
            isPresented = true
            bringDetailToFront()
            return
        }
        if hasBlockingInternalSheet {
            switch source {
            case .userSelection:
                bringDetailToFront()
            case .externalNotification:
                queuedExternalNavigation = PendingNavigationRequest(
                    path: newPath,
                    source: source,
                    configurationPresentation: configurationPresentation,
                    focusTaskInput: focusTaskInput
                )
                isPresented = true
                bringDetailToFront()
            }
            return
        }
        if leavesActiveDraft(for: newPath, configurationPresentation: configurationPresentation) {
            let request = PendingNavigationRequest(
                path: newPath,
                source: source,
                configurationPresentation: configurationPresentation,
                focusTaskInput: focusTaskInput,
                isCloseDetail: isCloseDetail
            )
            switch source {
            case .userSelection:
                pendingProtectedAction = nil
                pendingUserNavigation = request
                bringDetailToFront()
            case .externalNotification:
                queuedExternalNavigation = request
                isPresented = true
                bringDetailToFront()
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
        } else if path.last != newPath.last, hasInternalSheet {
            dismissInternalSheetsToken &+= 1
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
        pendingAutoOpenActiveRun = nil
        path = newPath
        if activeStartDraft?.isPromotedRemovedHostDraft != true {
            returnHostRouteAfterPromotedDraft = nil
        }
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
        if let last = newPath.last, case .host = last {
            // Returning to a Host root closes detail surfaces rather than focusing one.
        } else if newPath.last != nil {
            bringDetailToFront()
        }
    }

    /// Synchronously claims the pending user confirmation (and any deferred action)
    /// so SwiftUI's alert dismissal binding cannot cancel it before async cleanup runs.
    public func claimPendingUserNavigationForConfirmation() -> (request: PendingNavigationRequest, action: (@MainActor () -> Void)?)? {
        guard !isDiscardingActiveDraft, let request = pendingUserNavigation else { return nil }
        pendingUserNavigation = nil
        let action = pendingProtectedAction
        pendingProtectedAction = nil
        // Any notification already shown on the draft banner was superseded by
        // the user's explicit choice to switch/close instead of clicking Open.
        queuedExternalNavigation = nil
        isDiscardingActiveDraft = true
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

    /// Synchronously claims the queued external notification and enters discard lock
    /// so repeated banner clicks or edits cannot race before async cleanup begins.
    public func claimQueuedExternalNavigationForConfirmation() -> PendingNavigationRequest? {
        guard !isDiscardingActiveDraft, let request = queuedExternalNavigation else { return nil }
        queuedExternalNavigation = nil
        isDiscardingActiveDraft = true
        if hasInternalSheet {
            dismissInternalSheetsToken &+= 1
        }
        return request
    }

    public func confirmQueuedExternalNavigation() async {
        guard let request = claimQueuedExternalNavigationForConfirmation() else { return }
        await discardActiveDraftAndApply(request)
    }

    public func dismissQueuedExternalNavigation() {
        queuedExternalNavigation = nil
    }

    /// Applies any queued external notification jump once the active draft becomes clean
    /// (for example after the user clicks Reset/Clear without leaving). Pass
    /// `promoteQueuedRemovedHostDraft: true` when dismissing a blocking sidebar modal sheet
    /// so any removed-Host draft queued behind it surfaces once the sheet closes, without
    /// ever overwriting an explicit Host or Run switch.
    public func flushQueuedExternalNavigationIfClean(promoteQueuedRemovedHostDraft: Bool = false) {
        guard !isDiscardingActiveDraft else { return }
        if let request = queuedExternalNavigation {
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
            return
        }
        if promoteQueuedRemovedHostDraft, canActivatePromotedRemovedHostDraft, !hasOpenValidDetail() {
            promoteNextQueuedRemovedHostDraftIfNeeded()
        }
    }

    private func discardActiveDraftAndApply(
        _ request: PendingNavigationRequest,
        action: (@MainActor () -> Void)? = nil
    ) async {
        isDiscardingActiveDraft = true
        defer { isDiscardingActiveDraft = false }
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
        if request.isCloseDetail, !hasBlockingInternalSheet, pendingUserNavigation == nil, !queuedRemovedHostDrafts.isEmpty {
            isDiscardingActiveDraft = false
            if promoteNextQueuedRemovedHostDraftIfNeeded() {
                return
            }
        }
        returnHostRouteAfterPromotedDraft = nil
        if let action {
            if request.isCloseDetail {
                // Preserve user's explicit window-close intent over any notification
                // that arrived while draft cleanup was in flight.
                queuedExternalNavigation = nil
            }
            isDiscardingActiveDraft = false
            action()
            return
        }
        if handoffsExternalNotificationsToParent, request.source == .externalNotification {
            let latest = queuedExternalNavigation ?? request
            queuedExternalNavigation = nil
            readyExternalNotificationHandoff = latest
            isDiscardingActiveDraft = false
            return
        }
        applyNavigationImmediately(
            to: request.path,
            configurationPresentation: request.configurationPresentation,
            focusTaskInput: request.focusTaskInput
        )
        isDiscardingActiveDraft = false
        // Flush any external notification that arrived while discard cleanup was
        // in flight so it cannot strand once leaving StartView (e.g. for RunView).
        flushQueuedExternalNavigationIfClean()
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

    public func open(for pane: WorkspacePaneIdentity, route: String, autoOpenActiveRun: Bool = false) {
        applyNavigationImmediately(to: [.host(route), .agent(route: route, pane: pane)])
        pendingAutoOpenActiveRun = autoOpenActiveRun
            ? AutoOpenActiveRunToken(route: route, pane: pane)
            : nil
    }

    public func cancelPendingAutoOpenActiveRun(for route: String? = nil, pane: WorkspacePaneIdentity? = nil) {
        guard let token = pendingAutoOpenActiveRun else { return }
        if let route, token.route != route { return }
        if let pane, token.pane != pane { return }
        pendingAutoOpenActiveRun = nil
    }

    @discardableResult
    public func consumePendingAutoOpenActiveRun(
        tokenID: UUID,
        route: String,
        pane: WorkspacePaneIdentity
    ) -> Bool {
        guard
            let token = pendingAutoOpenActiveRun,
            token.id == tokenID,
            token.route == route,
            token.pane == pane else { return false }
        pendingAutoOpenActiveRun = nil
        return true
    }

    package func startRun(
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
        let attemptRequestID: UUID? = if case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _) = attempt {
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
            markStartRequestResolved(attemptRequestID, for: startedKey, confirmed: true)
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
                    bringDetailToFront()
                } else {
                    applyNavigationImmediately(to: targetPath)
                }
            }
        }
        return run
    }
}

/// Cross-platform pure state coordinator for iOS root `Rooms` / `Workflows`
/// tab routing, per-Agent Workflows sheet transitions, notifications, and deep links.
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
        routeExternalWorkflowPath(
            [.host(pairID), .run(route: pairID, hostID: target.hostID, id: target.runID)],
            pairID: pairID,
            pairedHostIDs: pairedHostIDs,
            mainNavigation: mainNavigation,
            agentSheetNavigation: agentSheetNavigation
        )
    }

    public static func routeScheduleNotification(
        target: AgentScheduleNotificationTarget,
        pairID: String,
        pairedHostIDs: Set<String>,
        mainNavigation: AgentWorkflowNavigation,
        agentSheetNavigation: AgentWorkflowNavigation
    ) -> (tab: IOSRootTab?, dismissAgentSheet: Bool, consumePending: Bool, replacesQueuedExternalAction: Bool, issue: String?) {
        routeExternalWorkflowPath(
            [.host(pairID), .schedule(route: pairID, hostID: target.hostID, id: target.scheduleID)],
            pairID: pairID,
            pairedHostIDs: pairedHostIDs,
            mainNavigation: mainNavigation,
            agentSheetNavigation: agentSheetNavigation
        )
    }

    private static func routeExternalWorkflowPath(
        _ path: [AgentWorkflowNavigation.Destination],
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
                agentSheetNavigation.open(path: path, source: .externalNotification)
                return (nil, false, true, true, nil)
            }
            return (nil, true, false, true, nil)
        }
        mainNavigation.open(path: path, source: .externalNotification)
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
        sheetNavigation.open(for: pane, route: route, autoOpenActiveRun: true)
    }

    public static func completeAgentSheetAllWorkflows(
        route: String,
        mainNavigation: AgentWorkflowNavigation
    ) -> IOSRootTab {
        mainNavigation.openHost(route: route, source: .userSelection)
        return .workflows
    }
}

import CtrlxNetworking
import Dependencies
import Foundation

/// Active backing source for `WorkspaceRoomStore`.
public enum WorkspaceRoomSource: Codable, Equatable, Hashable, Sendable {
    /// Metered Relay account storage (authoritative across all devices in the account).
    case relayAccount(accountID: String, auth: RelayRoomsAuthContext)
    /// Self-hosted `open` Relay mode using a designated Primary Mac Host via E2EE RPC.
    case primaryRemoteHost(pairID: String, hostID: UUID, hostName: String)
    /// Local Mac Host acting as its own Primary Host (open mode or offline standalone Mac).
    case localHost(hostID: UUID)
    /// Unconfigured viewer with neither a Relay account nor a chosen Primary Host.
    case unconfigured

    public var scopeKey: String {
        switch self {
        case let .relayAccount(accountID, auth):
            "relay:\(auth.server.lowercased()):\(accountID)"
        case let .primaryRemoteHost(pairID, hostID, _):
            "primary-remote:\(pairID):\(hostID.uuidString)"
        case let .localHost(hostID):
            "local-host:\(hostID.uuidString)"
        case .unconfigured:
            "unconfigured"
        }
    }

    public var accountID: String? {
        if case let .relayAccount(accountID, _) = self {
            return accountID
        }
        return nil
    }
}

/// Account-scoped Host visibility for the active `WorkspaceRoomSource`.
///
/// In metered multi-account pairings, only the local Mac (when authenticated to the same
/// account) and remote paired Hosts whose viewer credential resolved to the same `accountID`
/// are eligible to appear in Room creation, move, routing, Notes host selection, and cross-Host workflows.
/// In self-hosted `open` mode (`allowedRemotePairIDs == nil`), all paired Hosts are allowed.
public struct WorkspaceRoomHostScope: Codable, Equatable, Hashable, Sendable {
    public var allowsLocalHost: Bool
    /// `nil` means all paired remote Hosts are allowed (self-hosted `open` mode).
    /// Non-nil means only the listed `pairID`s belonging to the active Relay account are allowed.
    public var allowedRemotePairIDs: Set<String>?

    public init(allowsLocalHost: Bool = true, allowedRemotePairIDs: Set<String>? = nil) {
        self.allowsLocalHost = allowsLocalHost
        self.allowedRemotePairIDs = allowedRemotePairIDs
    }

    public static let unrestricted = WorkspaceRoomHostScope(allowsLocalHost: true, allowedRemotePairIDs: nil)
    public static let empty = WorkspaceRoomHostScope(allowsLocalHost: false, allowedRemotePairIDs: [])

    public func allowsRemoteHost(pairID: String) -> Bool {
        guard let allowedRemotePairIDs else { return true }
        return allowedRemotePairIDs.contains(pairID)
    }
}

public struct WorkspaceRoomSourceResolution: Equatable, Sendable {
    public let source: WorkspaceRoomSource
    public let hostScope: WorkspaceRoomHostScope
    /// Remote `pairID`s whose viewer credentials were definitively probed against the active Relay
    /// (whether admitted to the active account or rejected as belonging to another account).
    /// Pair IDs whose probes failed transiently are omitted so subsequent session updates retry them.
    public let probedRemotePairIDs: Set<String>

    public init(
        source: WorkspaceRoomSource,
        hostScope: WorkspaceRoomHostScope,
        probedRemotePairIDs: Set<String>? = nil
    ) {
        self.source = source
        self.hostScope = hostScope
        self.probedRemotePairIDs = probedRemotePairIDs ?? hostScope.allowedRemotePairIDs ?? []
    }
}

private struct PersistedRoomSourceState: Codable, Equatable, Sendable {
    package let source: WorkspaceRoomSource
    package let hostScope: WorkspaceRoomHostScope
}

/// Outcome of polling for a newly created/forked remote pane's durable identity
/// before binding it into a unified Room.
public enum RemoteRoomBindPollResult: Equatable, Sendable {
    case ready(hostID: UUID, paneID: UUID, displayName: String)
    case disconnected
    case timedOut
    case cancelled
}

public enum RemoteRoomBindPoller {
    @MainActor
    public static func poll(
        attempts: Int = 20,
        delay: Duration = .milliseconds(150),
        isConnected: @escaping @MainActor () -> Bool,
        lookup: @escaping @MainActor () -> (hostID: UUID, paneID: UUID, displayName: String)?,
        requestRefresh: @escaping @MainActor () async -> Void
    ) async -> RemoteRoomBindPollResult {
        guard attempts > 0 else { return .timedOut }
        for attempt in 0..<attempts {
            guard !Task.isCancelled else { return .cancelled }
            guard isConnected() else { return .disconnected }
            if let found = lookup() {
                return .ready(hostID: found.hostID, paneID: found.paneID, displayName: found.displayName)
            }
            guard attempt + 1 < attempts else { break }
            await requestRefresh()
            try? await Task.sleep(for: delay)
        }
        return Task.isCancelled ? .cancelled : (isConnected() ? .timedOut : .disconnected)
    }
}

/// Recorded when an Agent Create or Fork succeeded on its Host, but binding it into the
/// target unified Room failed (e.g. temporary offline/conflict). The Agent stays alive in
/// its Host Directory fallback and the user can retry binding without creating a second Agent.
public struct PendingRoomAgentBind: Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let roomID: UUID
    public let roomName: String
    public let hostID: UUID
    public let paneID: UUID
    public let agentDisplayName: String
    public let lastError: String

    public init(
        id: UUID = UUID(),
        roomID: UUID,
        roomName: String,
        hostID: UUID,
        paneID: UUID,
        agentDisplayName: String,
        lastError: String
    ) {
        self.id = id
        self.roomID = roomID
        self.roomName = roomName
        self.hostID = hostID
        self.paneID = paneID
        self.agentDisplayName = agentDisplayName
        self.lastError = lastError
    }
}

/// Abstraction over local or remote Primary Host E2EE execution of `ManageWorkspaceRooms`.
public struct WorkspaceRoomHostTransport: Sendable {
    public var execute: @Sendable (ManageWorkspaceRooms) async throws -> WorkspaceRoomsResponse

    public init(execute: @escaping @Sendable (ManageWorkspaceRooms) async throws -> WorkspaceRoomsResponse) {
        self.execute = execute
    }

    @MainActor
    public static func remote(pairID: String, manager: ViewerConnectionManager) -> WorkspaceRoomHostTransport? {
        guard let connection = manager.connection(for: pairID), connection.isHostConnected else {
            return nil
        }
        guard connection.relayClient.hostSupportsWorkspaceRooms else {
            return nil
        }
        return WorkspaceRoomHostTransport { request in
            let result = await manager.sendCommand(request, paneId: "", hostId: pairID, timeout: 15)
            switch result {
            case let .success(response):
                if !response.success {
                    throw WorkspaceRoomError(
                        code: .unavailable,
                        message: response.error ?? "Primary Room Host failed to process the request."
                    )
                }
                guard let payload = response.workspaceRooms else {
                    throw WorkspaceRoomError(
                        code: .unsupported,
                        message: "Primary Room Host did not return a Rooms payload. Update that Host to continue."
                    )
                }
                return payload
            case let .failure(error):
                throw WorkspaceRoomError(code: .offline, message: error.localizedDescription)
            }
        }
    }
}

/// Frozen Room storage source token captured before multi-step async flows (such as
/// remote Notes pinning + promotion) so switching Primary Host or account mid-flight
/// fails cleanly with `.conflict` instead of writing into the newly selected store (#11).
public struct WorkspaceRoomSourceToken: Equatable, Sendable {
    public let generation: UInt64
    public let sourceKey: String?

    public init(generation: UInt64, sourceKey: String?) {
        self.generation = generation
        self.sourceKey = sourceKey
    }
}

/// Persisted rollback entry queued when a remote Host's newly created promotion Notes
/// protection pin could not be cleared immediately (e.g. target Host disconnected before
/// `.unpinPromotionSource` succeeded) so the pin is automatically cleared on reconnect (#11).
public struct PendingRemoteNoteUnpin: Codable, Equatable, Hashable, Sendable {
    public let pairID: String
    public let roomID: UUID
    public let sourceKey: String
    public let pinID: UUID?

    public init(pairID: String, roomID: UUID, sourceKey: String, pinID: UUID? = nil) {
        self.pairID = pairID
        self.roomID = roomID
        self.sourceKey = sourceKey
        self.pinID = pinID
    }
}

/// Unified `@MainActor @Observable` client store for top-level Rooms across Mac and iOS.
///
/// Enforces:
/// - Strict source/account generation fencing so late responses from an old account or
///   old Primary Host are discarded rather than contaminating the active cache.
/// - Read-only cached fallback when the authoritative Relay or Primary Host is offline,
///   blocking member mutations and cross-Host workflow starts until reconnected.
/// - Atomic unassigned-session promotion (creating the Room and claiming initial members together).
/// - First-write-only Notes storage Host fixation with revision concurrency protection.
/// - Safe `isAuthoritativeForNotesReconcile` signal so Host `AgentNotesStore` never prunes
///   Room notes during startup, offline cache mode, or account transitions.
@MainActor
@Observable
final public class WorkspaceRoomStore {
    public private(set) var source: WorkspaceRoomSource = .unconfigured
    public private(set) var hostScope: WorkspaceRoomHostScope = .unrestricted
    public private(set) var probedRemotePairIDs: Set<String> = []
    public private(set) var snapshot = WorkspaceRoomsSnapshot()
    public private(set) var isAuthoritativeOnline = false
    public private(set) var hasCompletedAuthoritativeLoad = false
    public private(set) var isLoading = false
    public private(set) var lastError: String?
    public private(set) var pendingBinds: [PendingRoomAgentBind] = []

    /// True when the local Mac belongs to the active Room account/scope.
    public func allowsLocalHostForRooms() -> Bool {
        hostScope.allowsLocalHost
    }

    /// True when the paired remote Host `pairID` belongs to the active Room account/scope.
    public func allowsRemoteHost(pairID: String) -> Bool {
        hostScope.allowsRemoteHost(pairID: pairID)
    }

    /// True when `pairID` (`nil` for local Mac) belongs to the active Room account/scope.
    public func allowsRoomHost(pairID: String?) -> Bool {
        if let pairID {
            return allowsRemoteHost(pairID: pairID)
        }
        return allowsLocalHostForRooms()
    }

    /// True when `hostID` (on `pairID`, or `nil` for local Mac) is eligible to store durable
    /// `RoomNotes` for unified Rooms owned by this store.
    /// - Accessing an already-fixed `fixedNotesHostID` (e.g. a non-primary Host's session promoted
    ///   in place with zero Notes migration): allowed whenever `hostID == fixedNotesHostID` and
    ///   `pairID` is in `hostScope`.
    /// - Choosing a Host for an unclaimed Room (`fixedNotesHostID == nil`):
    ///   - Hosted Relay account (`.relayAccount`): any online same-account Mac in `hostScope`
    ///     syncs the same authoritative Room catalog and can resolve the Room.
    ///   - Self-hosted open mode (`.localHost` / `.primaryRemoteHost`): only the authoritative
    ///     Room-owning primary Mac holds the Room definitions; fixing `notesHostID` to another
    ///     paired Mac running its own local Room store would wedge Notes with `notFound`.
    public func allowsNotesStorageHost(
        hostID: UUID,
        pairID: String?,
        fixedNotesHostID: UUID? = nil
    ) -> Bool {
        guard allowsRoomHost(pairID: pairID) else { return false }
        if let fixedNotesHostID {
            return hostID == fixedNotesHostID
        }
        switch source {
        case .unconfigured:
            return false
        case .relayAccount:
            return true
        case let .localHost(ownerHostID):
            return pairID == nil && hostID == ownerHostID
        case let .primaryRemoteHost(ownerPairID, ownerHostID, _):
            return pairID == ownerPairID && hostID == ownerHostID
        }
    }

    /// True when the store has a live authoritative connection allowing Room mutations
    /// and fresh cross-Host Workflow membership verification.
    public var canMutate: Bool {
        switch source {
        case .unconfigured:
            false
        case .localHost:
            localHostTransport != nil
        case .relayAccount,
             .primaryRemoteHost:
            isAuthoritativeOnline
        }
    }

    public var isReadOnlyCache: Bool {
        switch source {
        case .relayAccount,
             .primaryRemoteHost:
            !isAuthoritativeOnline
        case .localHost,
             .unconfigured:
            false
        }
    }

    /// True only when this store holds a freshly confirmed authoritative Room list for the
    /// active source (never during initialization, offline cache, unconfigured state,
    /// credential transitions, or while a newer revision hint refresh is still in flight).
    /// `AgentNotesStore.reconcile` MUST NOT prune synced Room notes while this is `false` (#11).
    public var isAuthoritativeForNotesReconcile: Bool {
        pendingCredentialChanges == 0
            && !isResolvingSource
            && source != .unconfigured
            && isAuthoritativeOnline
            && hasCompletedAuthoritativeLoad
            && pendingHintRevision <= snapshot.revision
    }

    /// Captures the active source generation and source key before async pre-steps (#11).
    public func captureSourceToken() -> WorkspaceRoomSourceToken {
        WorkspaceRoomSourceToken(generation: sourceGeneration, sourceKey: notesReconcileSourceKey)
    }

    /// Monotonically incremented whenever an authoritative refresh or snapshot application
    /// completes, allowing Host Notes reconciliation to retire same-source promotion guards (#11).
    public private(set) var refreshCompletedEpoch: UInt64 = 0

    /// Logical clock timestamp captured when the currently installed authoritative `snapshot`
    /// was requested (0 for offline caches). Any in-flight query started before
    /// `recordFreshnessBarrier()` has `authoritativeSnapshotRequestEpoch < barrier` so it
    /// cannot attest that a newly pinned promotion has landed (#11).
    public private(set) var authoritativeSnapshotRequestEpoch: UInt64 = 0

    /// Advances and returns a monotonic logical freshness barrier for the active store (#11).
    @discardableResult
    public func recordFreshnessBarrier() -> UInt64 {
        freshnessClock &+= 1
        return freshnessClock
    }

    /// Optional Host hook invoked whenever authoritative Room state finishes updating so
    /// deferred Notes reconciliation runs promptly after a hint-triggered refresh lands (#11).
    @ObservationIgnored public var onNotesReconcileStateChanged: (@MainActor () -> Void)?

    /// Fetches a fresh live Room snapshot from a specific paired Host (used when a self-hosted
    /// Host with its own local Room store verifies a remote close initiated under another
    /// paired Primary Host) (#2/#3).
    public func fetchRemoteHostSnapshot(pairID: String, expectedHostID: UUID) async throws -> WorkspaceRoomsSnapshot {
        guard let transport = remoteHostTransportProvider?(pairID) else {
            throw WorkspaceRoomError(code: .offline, message: "Primary Room Host is offline.")
        }
        let reply = try await transport.execute(ManageWorkspaceRooms(.list, expectedHostID: expectedHostID))
        if let error = reply.error {
            throw error
        }
        return reply.snapshot
    }

    public var rooms: [WorkspaceRoom] {
        snapshot.rooms
    }

    public var claimedAgentIDs: Set<AgentID> {
        snapshot.claimedAgentIDs
    }

    /// Claimed Agent IDs that apply to a paired remote Host's unassigned Folder views.
    /// Hosts outside the active Room account scope (`allowsRemoteHost(pairID:) == false`)
    /// stay isolated from this store's Rooms so their Folder views never filter out their
    /// own panes based on another account's or unverified Room claims.
    public func claimedAgentIDs(forRemotePairID pairID: String) -> Set<AgentID> {
        allowsRemoteHost(pairID: pairID) ? claimedAgentIDs : []
    }

    /// Promoted Room IDs that apply to a paired remote Host's unassigned Folder list.
    public func promotedRoomIDs(forRemotePairID pairID: String) -> Set<UUID> {
        allowsRemoteHost(pairID: pairID) ? Set(rooms.map(\.id)) : []
    }

    /// Returns Room IDs whose durable Notes live on `hostID`.
    public func notesRoomIDs(ownedBy hostID: UUID) -> Set<UUID> {
        Set(snapshot.rooms.compactMap { $0.notesHostID == hostID ? $0.id : nil })
    }

    /// Stable ownership key identifying the active Room source/account so Host
    /// `AgentNotesStore` distinguishes cross-account/source switches from genuine
    /// same-source Room deletion.
    public var notesReconcileSourceKey: String? {
        switch source {
        case let .relayAccount(accountID, _):
            "relay:\(accountID)"
        case let .localHost(hostID):
            "local:\(hostID.uuidString)"
        case let .primaryRemoteHost(_, ownerHostID, _):
            "local:\(ownerHostID.uuidString)"
        case .unconfigured:
            nil
        }
    }

    @ObservationIgnored
    @Dependency(RelayRoomsClient.self) private var relayClient

    @ObservationIgnored private var cacheDirectory: URL?
    @ObservationIgnored private var sourceGeneration: UInt64 = 0
    @ObservationIgnored private var resolutionGeneration: UInt64 = 0
    @ObservationIgnored private var inFlightResolutionPairIDs: (generation: UInt64, pairIDs: Set<String>)?
    @ObservationIgnored private var mutationEpoch: UInt64 = 0
    @ObservationIgnored private var freshnessClock: UInt64 = 0
    @ObservationIgnored private var localHostTransport: WorkspaceRoomHostTransport?
    @ObservationIgnored private var remoteHostTransportProvider: (@MainActor @Sendable (String) -> WorkspaceRoomHostTransport?)?
    @ObservationIgnored private var sourceResolver: (@MainActor @Sendable () async -> Void)?
    @ObservationIgnored private var isResolvingSource = false
    @ObservationIgnored private var pendingCredentialChanges = 0
    @ObservationIgnored private var preCredentialChangeRelayState: (source: WorkspaceRoomSource, hostScope: WorkspaceRoomHostScope)?
    @ObservationIgnored private var activeRefreshTask: Task<WorkspaceRoomsSnapshot?, Never>?
    @ObservationIgnored private var activeRefreshStartEpoch: UInt64 = 0
    @ObservationIgnored private var pendingHintRevision = 0
    @ObservationIgnored private var hintGeneration: UInt64 = 0
    @ObservationIgnored private var storedPendingRemoteNoteUnpins: [PendingRemoteNoteUnpin] = []
    @ObservationIgnored private var inFlightRemoteNoteUnpins: Set<PendingRemoteNoteUnpin> = []
    @ObservationIgnored private var pendingRemoteNoteUnpinGenerations: [PendingRemoteNoteUnpin: UInt64] = [:]

    public init(
        cacheDirectory: URL? = nil,
        localHostTransport: WorkspaceRoomHostTransport? = nil,
        remoteHostTransportProvider: (@MainActor @Sendable (String) -> WorkspaceRoomHostTransport?)? = nil
    ) {
        self.cacheDirectory = cacheDirectory
        self.localHostTransport = localHostTransport
        self.remoteHostTransportProvider = remoteHostTransportProvider
        restoreLastPersistedSourceIfUnconfigured()
        restorePendingRemoteNoteUnpins()
    }

    public func configureCacheDirectory(_ directory: URL?) {
        cacheDirectory = directory
        restoreLastPersistedSourceIfUnconfigured()
        restorePendingRemoteNoteUnpins()
    }

    public func configureTransports(
        localHost: WorkspaceRoomHostTransport?,
        remoteHostProvider: (@MainActor @Sendable (String) -> WorkspaceRoomHostTransport?)?
    ) {
        localHostTransport = localHost
        remoteHostTransportProvider = remoteHostProvider
        if case .localHost = source {
            isAuthoritativeOnline = localHost != nil
        }
    }

    public func configureSourceResolver(_ resolver: (@MainActor @Sendable () async -> Void)?) {
        sourceResolver = resolver
    }

    /// Begins a Relay account credential update transaction right before writing Keychain.
    public func beginRelayCredentialChange() {
        if pendingCredentialChanges == 0, case .relayAccount = source {
            preCredentialChangeRelayState = (source: source, hostScope: hostScope)
        }
        pendingCredentialChanges += 1
        switch source {
        case .relayAccount:
            resolutionGeneration &+= 1
            inFlightResolutionPairIDs = nil
            configureSource(.unconfigured)
        case .unconfigured:
            resolutionGeneration &+= 1
            inFlightResolutionPairIDs = nil
        case .localHost,
             .primaryRemoteHost:
            break
        }
    }

    /// Completes a Relay account credential update transaction after Keychain persistence returns.
    public func finishRelayCredentialChange(validatedAccountID: String?, serverURL: String) {
        guard pendingCredentialChanges > 0 else { return }
        pendingCredentialChanges -= 1
        guard pendingCredentialChanges == 0 else { return }
        let priorState = preCredentialChangeRelayState
        preCredentialChangeRelayState = nil

        let trimmedServer = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if
            let accountID = validatedAccountID?.trimmingCharacters(in: .whitespacesAndNewlines),
            !accountID.isEmpty,
            !trimmedServer.isEmpty {
            let nextSource = WorkspaceRoomSource.relayAccount(
                accountID: accountID,
                auth: RelayRoomsAuthContext(server: trimmedServer, pairID: nil, role: nil)
            )
            let preservedScope: WorkspaceRoomHostScope? = if
                let priorState,
                case let .relayAccount(priorAccountID, priorAuth) = priorState.source,
                priorAccountID == accountID,
                priorAuth.server.caseInsensitiveCompare(trimmedServer) == .orderedSame {
                priorState.hostScope
            } else {
                nil
            }
            configureSource(nextSource, hostScope: preservedScope)
        } else if let priorState, source == .unconfigured {
            configureSource(priorState.source, hostScope: priorState.hostScope)
        }
    }

    /// Switches the authoritative Room source. Increments `sourceGeneration` so all
    /// in-flight responses from the previous source are unconditionally dropped.
    public func configureSource(
        _ nextSource: WorkspaceRoomSource,
        hostScope nextHostScope: WorkspaceRoomHostScope? = nil
    ) {
        let resolvedScope = nextHostScope ?? Self.defaultHostScope(for: nextSource)
        if nextSource == source {
            if hostScope != resolvedScope {
                hostScope = resolvedScope
                if nextSource != .unconfigured {
                    savePersistedSource(PersistedRoomSourceState(source: nextSource, hostScope: resolvedScope))
                }
            }
            return
        }
        sourceGeneration &+= 1
        mutationEpoch = 0
        authoritativeSnapshotRequestEpoch = 0
        pendingHintRevision = 0
        hintGeneration = 0
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        isLoading = false
        hasCompletedAuthoritativeLoad = false
        source = nextSource
        hostScope = resolvedScope
        probedRemotePairIDs = resolvedScope.allowedRemotePairIDs ?? []
        lastError = nil
        pendingBinds.removeAll()
        switch nextSource {
        case .unconfigured:
            snapshot = WorkspaceRoomsSnapshot()
            isAuthoritativeOnline = false
            clearPersistedSource()
        case .localHost:
            snapshot = loadCachedSnapshot(for: nextSource) ?? WorkspaceRoomsSnapshot()
            isAuthoritativeOnline = localHostTransport != nil
            savePersistedSource(PersistedRoomSourceState(source: nextSource, hostScope: resolvedScope))
        case .relayAccount,
             .primaryRemoteHost:
            snapshot = loadCachedSnapshot(for: nextSource) ?? WorkspaceRoomsSnapshot(accountID: nextSource.accountID)
            isAuthoritativeOnline = false
            savePersistedSource(PersistedRoomSourceState(source: nextSource, hostScope: resolvedScope))
        }
    }

    public func configureResolution(_ resolution: WorkspaceRoomSourceResolution) {
        configureSource(resolution.source, hostScope: resolution.hostScope)
        probedRemotePairIDs = resolution.probedRemotePairIDs
    }

    public func clearProbedRemotePairID(_ pairID: String) {
        probedRemotePairIDs.remove(pairID)
    }

    public func needsRemoteScopeProbe(pairID: String) -> Bool {
        guard case .relayAccount = source else { return false }
        if probedRemotePairIDs.contains(pairID) {
            return false
        }
        if let inFlight = inFlightResolutionPairIDs, inFlight.pairIDs.contains(pairID) {
            return false
        }
        return true
    }

    /// True while source discovery, scope probing, or an authoritative Rooms
    /// refresh is actively running.
    public var isOwnershipRefreshInFlight: Bool {
        activeRefreshTask != nil || isResolvingSource || inFlightResolutionPairIDs != nil
    }

    /// True when Room membership for `pairID` is not yet authoritatively confirmed
    /// (cold-start source discovery, pending scope probe, unrefreshed/offline state,
    /// or a newer revision hint still awaiting fetch).
    public func needsAuthoritativeRoomOwnershipCheck(forPairID pairID: String) -> Bool {
        if source == .unconfigured || isResolvingSource || inFlightResolutionPairIDs != nil {
            return true
        }
        if needsRemoteScopeProbe(pairID: pairID) {
            return true
        }
        guard allowsRemoteHost(pairID: pairID) else {
            return false
        }
        return !isAuthoritativeOnline
            || !hasCompletedAuthoritativeLoad
            || pendingHintRevision > snapshot.revision
            || activeRefreshTask != nil
    }

    @discardableResult
    public func resolveAndConfigure(
        serverURL: String,
        credentialProbes: [WorkspaceRoomSourceResolver.CredentialProbe],
        preferredPrimaryPairID: String?,
        remoteHosts: [WorkspaceRoomSourceResolver.RemoteHostCandidate],
        localHostID: UUID?,
        accessClient: RelayAccessClient
    ) async -> WorkspaceRoomsSnapshot? {
        guard pendingCredentialChanges == 0 else { return nil }
        resolutionGeneration &+= 1
        let gen = resolutionGeneration
        let probedCandidates = Set(credentialProbes.compactMap { $0.role == "viewer" ? $0.pairID : nil })
        inFlightResolutionPairIDs = (generation: gen, pairIDs: probedCandidates)
        defer {
            if inFlightResolutionPairIDs?.generation == gen {
                inFlightResolutionPairIDs = nil
            }
        }
        let resolution = await WorkspaceRoomSourceResolver.resolveWithScope(
            serverURL: serverURL,
            credentialProbes: credentialProbes,
            preferredPrimaryPairID: preferredPrimaryPairID,
            remoteHosts: remoteHosts,
            localHostID: localHostID,
            previousSource: source,
            previousScope: hostScope,
            accessClient: accessClient
        )
        guard resolutionGeneration == gen else { return nil }
        configureResolution(resolution)
        if inFlightResolutionPairIDs?.generation == gen {
            inFlightResolutionPairIDs = nil
        }
        return await refresh()
    }

    /// Handles a push/session-state revision hint from Relay WS (`roomsChanged`, `isRelayPush == true`)
    /// or Primary Host `SessionStateMessage.workspaceRoomsRevision` (`isRelayPush == false`).
    /// Strictly gated by the active authoritative `source` so unrelated paired Hosts or mismatched
    /// push channels can never poison `pendingHintRevision` or block Notes reconciliation (#11).
    public func handleRevisionHint(
        _ remoteRevision: Int,
        fromPairID pairID: String? = nil,
        isRelayPush: Bool = true
    ) {
        switch source {
        case .unconfigured,
             .localHost:
            return
        case let .primaryRemoteHost(activePairID, _, _):
            guard !isRelayPush, pairID == activePairID else { return }
        case .relayAccount:
            guard isRelayPush else { return }
            if let pairID {
                guard allowsRemoteHost(pairID: pairID) else { return }
            } else if !allowsLocalHostForRooms() {
                return
            }
        }
        if remoteRevision > pendingHintRevision {
            pendingHintRevision = remoteRevision
            hintGeneration &+= 1
        }
        guard remoteRevision > snapshot.revision || !isAuthoritativeOnline else { return }
        Task { [weak self] in
            _ = await self?.refresh()
        }
    }

    public func handleRemoteHostSessionState(
        pairID: String,
        hostID: UUID?,
        hostName: String,
        supportsWorkspaceRooms: Bool,
        revision: Int?
    ) {
        guard case let .primaryRemoteHost(activePairID, activeHostID, _) = source, activePairID == pairID else {
            return
        }
        if let hostID, hostID != activeHostID {
            configureSource(.primaryRemoteHost(pairID: pairID, hostID: hostID, hostName: hostName))
        }
        guard supportsWorkspaceRooms else {
            isAuthoritativeOnline = false
            return
        }
        if let revision {
            handleRevisionHint(revision, fromPairID: pairID, isRelayPush: false)
        } else if !isAuthoritativeOnline {
            Task { [weak self] in
                _ = await self?.refresh()
            }
        }
    }

    /// Returns queued remote Notes promotion-pin rollbacks waiting to be delivered on reconnect (#11).
    public func pendingRemoteNoteUnpins(forPairID pairID: String? = nil) -> [PendingRemoteNoteUnpin] {
        guard let pairID else { return storedPendingRemoteNoteUnpins }
        return storedPendingRemoteNoteUnpins.filter { $0.pairID == pairID }
    }

    /// Persists a rollback unpin entry for retry when `entry.pairID` next reconnects (#11).
    public func enqueuePendingRemoteNoteUnpin(_ entry: PendingRemoteNoteUnpin) {
        guard !entry.pairID.isEmpty, !entry.sourceKey.isEmpty else { return }
        pendingRemoteNoteUnpinGenerations[entry, default: 0] &+= 1
        if !storedPendingRemoteNoteUnpins.contains(entry) {
            storedPendingRemoteNoteUnpins.append(entry)
            savePendingRemoteNoteUnpins()
        }
    }

    /// Removes a queued rollback unpin for `(pairID, roomID, sourceKey, pinID)` once delivered (#11).
    public func clearPendingRemoteNoteUnpin(pairID: String, roomID: UUID, sourceKey: String, pinID: UUID? = nil) {
        let target = PendingRemoteNoteUnpin(pairID: pairID, roomID: roomID, sourceKey: sourceKey, pinID: pinID)
        pendingRemoteNoteUnpinGenerations[target, default: 0] &+= 1
        let previousCount = storedPendingRemoteNoteUnpins.count
        storedPendingRemoteNoteUnpins.removeAll { $0 == target }
        if storedPendingRemoteNoteUnpins.count != previousCount {
            savePendingRemoteNoteUnpins()
        }
    }

    /// Drops all queued rollback unpins for an unpaired Host (#11).
    public func clearPendingRemoteNoteUnpins(forPairID pairID: String) {
        let removed = storedPendingRemoteNoteUnpins.filter { $0.pairID == pairID }
        guard !removed.isEmpty else { return }
        for entry in removed {
            pendingRemoteNoteUnpinGenerations[entry, default: 0] &+= 1
        }
        storedPendingRemoteNoteUnpins.removeAll { $0.pairID == pairID }
        savePendingRemoteNoteUnpins()
    }

    /// Drains queued rollback unpins for `pairID` via `send`. An entry is cleared ONLY when
    /// `send` returns `true` and the entry was not re-enqueued while in flight (#11).
    public func drainPendingRemoteNoteUnpins(
        forPairID pairID: String,
        send: @MainActor @Sendable (PendingRemoteNoteUnpin) async -> Bool
    ) async {
        let entries = storedPendingRemoteNoteUnpins.filter { $0.pairID == pairID }
        guard !entries.isEmpty else { return }
        for entry in entries {
            guard storedPendingRemoteNoteUnpins.contains(entry), !inFlightRemoteNoteUnpins.contains(entry) else {
                continue
            }
            inFlightRemoteNoteUnpins.insert(entry)
            let generation = pendingRemoteNoteUnpinGenerations[entry, default: 0]
            let succeeded = await send(entry)
            inFlightRemoteNoteUnpins.remove(entry)
            if succeeded, pendingRemoteNoteUnpinGenerations[entry, default: 0] == generation {
                clearPendingRemoteNoteUnpin(pairID: entry.pairID, roomID: entry.roomID, sourceKey: entry.sourceKey, pinID: entry.pinID)
            }
        }
    }

    public func handleRemoteHostDisconnected(pairID: String) {
        if case let .primaryRemoteHost(activePairID, _, _) = source, activePairID == pairID {
            isAuthoritativeOnline = false
        }
    }

    public func applyLocalHostSnapshot(_ fresh: WorkspaceRoomsSnapshot, hostID: UUID) {
        guard case let .localHost(activeHostID) = source, activeHostID == hostID else { return }
        freshnessClock &+= 1
        let requestEpoch = freshnessClock
        if fresh.revision >= snapshot.revision {
            snapshot = fresh
            authoritativeSnapshotRequestEpoch = max(authoritativeSnapshotRequestEpoch, requestEpoch)
            if fresh.revision >= pendingHintRevision {
                pendingHintRevision = 0
            }
            isAuthoritativeOnline = true
            hasCompletedAuthoritativeLoad = true
            lastError = nil
            saveCachedSnapshot(fresh, for: source)
            refreshCompletedEpoch &+= 1
            onNotesReconcileStateChanged?()
        }
    }

    @discardableResult
    public func refresh(forceFresh: Bool = false) async -> WorkspaceRoomsSnapshot? {
        if !forceFresh, let existing = activeRefreshTask, activeRefreshStartEpoch == mutationEpoch {
            return await existing.value
        }
        let generation = sourceGeneration
        let startEpoch = mutationEpoch
        let startHintGeneration = hintGeneration
        let currentSource = source
        guard pendingCredentialChanges == 0 else {
            isAuthoritativeOnline = false
            return nil
        }
        if currentSource == .unconfigured {
            isAuthoritativeOnline = false
            if let sourceResolver, !isResolvingSource {
                isResolvingSource = true
                defer { isResolvingSource = false }
                await sourceResolver()
                if source != .unconfigured, isAuthoritativeOnline {
                    return snapshot
                }
            }
            return nil
        }

        freshnessClock &+= 1
        let requestEpoch = freshnessClock
        let task = Task<WorkspaceRoomsSnapshot?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            self.isLoading = true
            defer {
                if self.sourceGeneration == generation {
                    self.isLoading = false
                }
            }
            do {
                let fresh: WorkspaceRoomsSnapshot
                switch currentSource {
                case let .relayAccount(expectedAccountID, auth):
                    let loaded = try await self.relayClient.list(auth.withExpectedAccountID(expectedAccountID))
                    guard loaded.accountID == nil || loaded.accountID == expectedAccountID else {
                        throw WorkspaceRoomError(code: .unauthorized, message: "Relay credential belongs to a different account.")
                    }
                    fresh = loaded
                case let .primaryRemoteHost(pairID, hostID, _):
                    guard let transport = self.remoteHostTransportProvider?(pairID) else {
                        throw WorkspaceRoomError(code: .offline, message: "Primary Room Host is offline.")
                    }
                    let reply = try await transport.execute(ManageWorkspaceRooms(.list, expectedHostID: hostID))
                    if let error = reply.error {
                        throw error
                    }
                    fresh = reply.snapshot
                case let .localHost(hostID):
                    guard let transport = self.localHostTransport else {
                        throw WorkspaceRoomError(code: .unavailable, message: "Local Room storage is unavailable.")
                    }
                    let reply = try await transport.execute(ManageWorkspaceRooms(.list, expectedHostID: hostID))
                    if let error = reply.error {
                        throw error
                    }
                    fresh = reply.snapshot
                case .unconfigured:
                    return nil
                }
                guard self.sourceGeneration == generation else { return nil }
                self.isAuthoritativeOnline = true
                self.hasCompletedAuthoritativeLoad = true
                self.lastError = nil
                if fresh.revision >= self.snapshot.revision {
                    self.snapshot = fresh
                    self.authoritativeSnapshotRequestEpoch = max(self.authoritativeSnapshotRequestEpoch, requestEpoch)
                    self.saveCachedSnapshot(fresh, for: currentSource)
                    return fresh
                }
                return self.snapshot
            } catch let error as WorkspaceRoomError {
                guard self.sourceGeneration == generation else { return nil }
                if error.code == .unauthorized, case .relayAccount = currentSource {
                    self.invalidateUnauthorizedRelayAccount(error: error)
                    return nil
                }
                if error.code == .offline || error.code == .unavailable || error.code == .unauthorized {
                    self.isAuthoritativeOnline = false
                }
                self.lastError = error.localizedDescription
                return nil
            } catch {
                guard self.sourceGeneration == generation else { return nil }
                self.isAuthoritativeOnline = false
                self.lastError = error.localizedDescription
                return nil
            }
        }
        activeRefreshStartEpoch = startEpoch
        activeRefreshTask = task
        let result = await task.value
        if activeRefreshTask == task {
            activeRefreshTask = nil
        }
        guard sourceGeneration == generation else { return result }
        if result != nil, hintGeneration != startHintGeneration, pendingHintRevision > snapshot.revision {
            return await refresh(forceFresh: true)
        }
        if result != nil {
            if snapshot.revision >= pendingHintRevision {
                pendingHintRevision = 0
            }
            refreshCompletedEpoch &+= 1
            onNotesReconcileStateChanged?()
        }
        return result
    }

    /// Requires a live, freshly verified snapshot from the authoritative source (used before
    /// starting or saving a cross-Host Room Workflow so stale offline caches can never authorize it).
    public func verifyFreshMembership(
        roomID: UUID,
        requiredAgents: [AgentID]
    ) async throws -> WorkspaceRoom {
        guard let fresh = await refresh(forceFresh: true) else {
            throw WorkspaceRoomError(
                code: .offline,
                message: "Cannot verify Room membership while offline. Reconnect to start a cross-Host workflow."
            )
        }
        guard let room = fresh.room(id: roomID) else {
            throw WorkspaceRoomError(code: .notFound, message: "This Room no longer exists.")
        }
        for agentID in requiredAgents where !room.contains(agentID: agentID) {
            throw WorkspaceRoomError(
                code: .conflict,
                message: "All participating Agents must belong to Room \"\(room.name)\"."
            )
        }
        return room
    }

    /// Creates a new unified Room, optionally supplying a deterministic `id`, `notesHostID`,
    /// display metadata, and `initialMembers` in one atomic transaction (used when promoting
    /// an unassigned single-Host session in place while preserving its `sessionID` & Notes).
    public func createRoom(
        id: UUID? = nil,
        name: String,
        description: String? = nil,
        emoji: String? = nil,
        color: String? = nil,
        isPinned: Bool? = nil,
        notesHostID: UUID? = nil,
        initialMembers: [WorkspaceRoomInitialMember]? = nil,
        allowReassignExistingMembers: Bool? = nil,
        expectedSourceGeneration: UInt64? = nil
    ) async throws -> WorkspaceRoom {
        let request = CreateWorkspaceRoomRequest(
            id: id,
            name: name,
            description: description,
            emoji: emoji,
            color: color,
            isPinned: isPinned,
            notesHostID: notesHostID,
            initialMembers: initialMembers,
            allowReassignExistingMembers: allowReassignExistingMembers
        )
        let response = try await mutate(
            relay: { auth in try await self.relayClient.create(request, auth) },
            hostOperation: .create(request),
            expectedSourceGeneration: expectedSourceGeneration
        )
        guard let created = response.room ?? response.snapshot.rooms.last else {
            throw WorkspaceRoomError(code: .unavailable, message: "Room was not returned after creation.")
        }
        return created
    }

    /// Atomically promotes an unassigned single-Host session into a unified `WorkspaceRoom`
    /// using its existing `sessionID` and `notesHostID`, optionally moving an additional dragged
    /// Agent into it in the same transaction. If another device concurrently promoted the same
    /// `sessionID` first (`.conflict`), reloads fresh state and returns the existing Room.
    public func promoteUnassignedSession(
        sessionID: UUID,
        hostID: UUID,
        name: String,
        description: String? = nil,
        emoji: String? = nil,
        color: String? = nil,
        isPinned: Bool = false,
        sessionPaneIDs: [UUID],
        additionalMember: WorkspaceRoomInitialMember? = nil,
        expectedSourceGeneration: UInt64? = nil
    ) async throws -> WorkspaceRoom {
        if let expectedSourceGeneration, sourceGeneration != expectedSourceGeneration {
            throw WorkspaceRoomError(code: .conflict, message: "Active Room storage changed while promoting.")
        }
        let explicitAdditional = additionalMember.map {
            WorkspaceRoomInitialMember(
                hostID: $0.hostID,
                paneID: $0.paneID,
                sortOrder: $0.sortOrder,
                allowReassign: true
            )
        }
        func buildInitialMembers(excluding claimedElsewhere: Set<AgentID>) -> [WorkspaceRoomInitialMember] {
            var members: [WorkspaceRoomInitialMember] = sessionPaneIDs.compactMap { paneID in
                let agentID = AgentID(hostID: hostID, paneID: paneID)
                guard !claimedElsewhere.contains(agentID) else { return nil }
                return WorkspaceRoomInitialMember(hostID: hostID, paneID: paneID, allowReassign: false)
            }
            if let explicitAdditional {
                members.removeAll { $0.agentID == explicitAdditional.agentID }
                members.append(explicitAdditional)
            }
            return members
        }
        func convergeIntoExisting(_ existing: WorkspaceRoom) async throws -> WorkspaceRoom {
            for paneID in sessionPaneIDs {
                try await assignUnassignedMemberIfStillUnclaimed(
                    hostID: hostID,
                    paneID: paneID,
                    to: existing.id,
                    expectedSourceGeneration: expectedSourceGeneration
                )
            }
            if let explicitAdditional, !(room(id: existing.id) ?? existing).contains(agentID: explicitAdditional.agentID) {
                try await assignMember(
                    hostID: explicitAdditional.hostID,
                    paneID: explicitAdditional.paneID,
                    to: existing.id,
                    enforceCurrentSource: false,
                    expectedSourceGeneration: expectedSourceGeneration
                )
            }
            return room(id: existing.id) ?? existing
        }

        do {
            return try await createRoom(
                id: sessionID,
                name: name,
                description: description,
                emoji: emoji,
                color: color,
                isPinned: isPinned,
                notesHostID: hostID,
                initialMembers: buildInitialMembers(excluding: []),
                allowReassignExistingMembers: false,
                expectedSourceGeneration: expectedSourceGeneration
            )
        } catch let error as WorkspaceRoomError where error.code == .conflict {
            guard expectedSourceGeneration == nil || sourceGeneration == expectedSourceGeneration else {
                throw error
            }
            guard let fresh = await refresh(forceFresh: true) else {
                throw error
            }
            guard expectedSourceGeneration == nil || sourceGeneration == expectedSourceGeneration else {
                throw WorkspaceRoomError(code: .conflict, message: "Active Room storage changed while promoting.")
            }
            if let existing = fresh.room(id: sessionID) {
                return try await convergeIntoExisting(existing)
            }
            // No concurrent promotion created `sessionID`, so the conflict came from one or more
            // originally unassigned session panes being concurrently claimed by another Room.
            // Retry once excluding newly claimed panes (without ever stealing them).
            let retryMembers = buildInitialMembers(excluding: fresh.claimedAgentIDs)
            do {
                return try await createRoom(
                    id: sessionID,
                    name: name,
                    description: description,
                    emoji: emoji,
                    color: color,
                    isPinned: isPinned,
                    notesHostID: hostID,
                    initialMembers: retryMembers,
                    allowReassignExistingMembers: false,
                    expectedSourceGeneration: expectedSourceGeneration
                )
            } catch let retryError as WorkspaceRoomError where retryError.code == .conflict {
                guard expectedSourceGeneration == nil || sourceGeneration == expectedSourceGeneration else {
                    throw retryError
                }
                if let reloaded = await refresh(forceFresh: true), let existing = reloaded.room(id: sessionID) {
                    return try await convergeIntoExisting(existing)
                }
                throw retryError
            }
        }
    }

    private func assignUnassignedMemberIfStillUnclaimed(
        hostID: UUID,
        paneID: UUID,
        to targetRoomID: UUID,
        expectedSourceGeneration: UInt64? = nil
    ) async throws {
        let memberID = AgentID(hostID: hostID, paneID: paneID)
        for attempt in 0..<2 {
            if let expectedSourceGeneration, sourceGeneration != expectedSourceGeneration {
                throw WorkspaceRoomError(code: .conflict, message: "Active Room storage changed while promoting.")
            }
            guard snapshot.room(containing: memberID) == nil else { return }
            do {
                try await assignMember(
                    hostID: hostID,
                    paneID: paneID,
                    to: targetRoomID,
                    enforceCurrentSource: true,
                    expectedSourceGeneration: expectedSourceGeneration
                )
                return
            } catch let error as WorkspaceRoomError where error.code == .conflict {
                guard expectedSourceGeneration == nil || sourceGeneration == expectedSourceGeneration else {
                    throw error
                }
                _ = await refresh(forceFresh: true)
                // If another Room claimed this pane before commit, leave it untouched.
                if snapshot.room(containing: memberID) != nil {
                    return
                }
                if attempt == 1 {
                    throw error
                }
            }
        }
    }

    public var supportsRoomTabLayout: Bool {
        switch source {
        case .localHost:
            return true
        case .relayAccount,
             .primaryRemoteHost:
            return snapshot.supportsTabLayout == true
        case .unconfigured:
            return false
        }
    }

    public func updateRoom(
        id: UUID,
        name: String? = nil,
        description: String? = nil,
        clearDescription: Bool? = nil,
        emoji: String? = nil,
        clearEmoji: Bool? = nil,
        color: String? = nil,
        clearColor: Bool? = nil,
        isPinned: Bool? = nil,
        notesHostID: UUID? = nil,
        sortOrder: Int? = nil,
        tabLayout: WorkspaceRoomTabLayout? = nil,
        clearTabLayout: Bool? = nil,
        expectedRevision: Int,
        expectedSourceGeneration: UInt64? = nil
    ) async throws -> WorkspaceRoom {
        let request = UpdateWorkspaceRoomRequest(
            name: name,
            description: description,
            clearDescription: clearDescription,
            emoji: emoji,
            clearEmoji: clearEmoji,
            color: color,
            clearColor: clearColor,
            isPinned: isPinned,
            notesHostID: notesHostID,
            sortOrder: sortOrder,
            tabLayout: tabLayout,
            clearTabLayout: clearTabLayout,
            expectedRevision: expectedRevision
        )
        let response = try await mutate(
            relay: { auth in try await self.relayClient.update(id, request, auth) },
            hostOperation: .update(roomID: id, request),
            expectedSourceGeneration: expectedSourceGeneration
        )
        guard let updated = response.room ?? response.snapshot.room(id: id) else {
            throw WorkspaceRoomError(code: .notFound, message: "This Room no longer exists.")
        }
        return updated
    }

    /// Updates a unified Room's synced cross-Host tab layout under `expectedRevision` and
    /// `sourceGeneration` isolation. Fails explicitly before send when the active Room service
    /// does not advertise `supportsTabLayout` or when `transform` throws/rejects a stale edit,
    /// and refreshes authoritative state on `.conflict`.
    public func updateRoomTabLayout(
        roomID: UUID,
        transform: @MainActor (WorkspaceRoomTabLayout, WorkspaceRoom) throws -> WorkspaceRoomTabLayout?
    ) async throws -> WorkspaceRoom {
        guard supportsRoomTabLayout else {
            throw WorkspaceRoomError(
                code: .unsupported,
                message: "Update the Room service or Primary Host to sync cross-Host Room tab layouts.",
                isBeforeSend: true
            )
        }
        let capturedGeneration = sourceGeneration
        guard let current = room(id: roomID) else {
            throw WorkspaceRoomError(code: .notFound, message: "This Room no longer exists.", isBeforeSend: true)
        }
        guard let nextLayout = try transform(current.tabLayout ?? WorkspaceRoomTabLayout(), current) else {
            throw WorkspaceRoomError(
                code: .conflict,
                message: "The Room tabs changed before this edit could be saved. Refresh and try again.",
                isBeforeSend: true
            )
        }
        let validated = try nextLayout.validated()
        do {
            return try await updateRoom(
                id: roomID,
                tabLayout: validated,
                expectedRevision: current.revision,
                expectedSourceGeneration: capturedGeneration
            )
        } catch let error as WorkspaceRoomError where error.code == .conflict {
            if sourceGeneration == capturedGeneration {
                _ = await refresh(forceFresh: true)
            }
            throw error
        }
    }

    /// Fixes a Room's `notesHostID` on first write under `expectedRevision`.
    /// If another device concurrently chose a `notesHostID` first, refreshes and returns the
    /// authoritative winning Room instead of silently switching storage Hosts.
    public func claimNotesHostIfUnset(roomID: UUID, hostID: UUID) async throws -> WorkspaceRoom {
        guard let current = room(id: roomID) else {
            throw WorkspaceRoomError(code: .notFound, message: "This Room no longer exists.")
        }
        if let existing = current.notesHostID {
            if existing == hostID {
                return current
            }
            throw WorkspaceRoomError(code: .conflict, message: "This Room's Notes storage Host is already fixed.")
        }
        do {
            return try await updateRoom(
                id: roomID,
                notesHostID: hostID,
                expectedRevision: current.revision
            )
        } catch let error as WorkspaceRoomError where error.code == .conflict {
            if let fresh = await refresh(forceFresh: true), let reloaded = fresh.room(id: roomID) {
                if reloaded.notesHostID == hostID {
                    return reloaded
                }
                if reloaded.notesHostID != nil {
                    throw WorkspaceRoomError(
                        code: .conflict,
                        message: "Another device already chose a Notes storage Host for this Room."
                    )
                }
                return try await updateRoom(
                    id: roomID,
                    notesHostID: hostID,
                    expectedRevision: reloaded.revision
                )
            }
            throw error
        }
    }

    /// Deletes the Room and detaches its members. Never kills any underlying Agent process.
    public func deleteRoom(id: UUID, expectedRevision: Int? = nil) async throws {
        _ = try await mutate(
            relay: { auth in try await self.relayClient.delete(id, expectedRevision, auth) },
            hostOperation: .delete(roomID: id, expectedRevision: expectedRevision)
        )
        pendingBinds.removeAll { $0.roomID == id }
    }

    /// Captures the Room ownership of an Agent at the moment a move/remove action
    /// or `New Room…` dialog begins, so concurrent cross-device moves cannot be
    /// silently overwritten when the action completes.
    public struct ExpectedMemberSource: Equatable, Sendable {
        public let roomID: UUID?
        public let revision: Int?

        public init(roomID: UUID?, revision: Int?) {
            self.roomID = roomID
            self.revision = revision
        }
    }

    public func captureExpectedSource(for agentID: AgentID) -> ExpectedMemberSource {
        let current = snapshot.room(containing: agentID)
        return ExpectedMemberSource(roomID: current?.id, revision: current?.revision)
    }

    /// Atomically assigns or moves `(hostID, paneID)` to `targetRoomID` (or `nil` to unassign),
    /// checking expected source/target revisions when supplied.
    public func assignMember(
        hostID: UUID,
        paneID: UUID,
        to targetRoomID: UUID?,
        sortOrder: Int? = nil,
        enforceCurrentSource: Bool = true,
        expectedSource: ExpectedMemberSource? = nil,
        expectedSourceGeneration: UInt64? = nil
    ) async throws {
        let agentID = AgentID(hostID: hostID, paneID: paneID)
        let currentSource = snapshot.room(containing: agentID)
        let sourceRoomID: UUID?
        let sourceRevision: Int?
        let hasExpectedSource: Bool
        if let expectedSource {
            guard currentSource?.id == expectedSource.roomID else {
                throw WorkspaceRoomError(
                    code: .conflict,
                    message: "This Agent was moved to another Room on another device."
                )
            }
            if expectedSource.roomID != nil, let expectedRevision = expectedSource.revision, currentSource?.revision != expectedRevision {
                throw WorkspaceRoomError(
                    code: .conflict,
                    message: "This Agent’s Room changed on another device. Try again."
                )
            }
            sourceRoomID = expectedSource.roomID
            sourceRevision = expectedSource.revision
            hasExpectedSource = true
        } else {
            sourceRoomID = currentSource?.id
            sourceRevision = currentSource?.revision
            hasExpectedSource = enforceCurrentSource
        }
        let targetRoom = targetRoomID.flatMap { snapshot.room(id: $0) }
        let request = AssignWorkspaceRoomMemberRequest(
            hostID: hostID,
            paneID: paneID,
            targetRoomID: targetRoomID,
            expectedSourceRoomID: sourceRoomID,
            hasExpectedSourceRoom: hasExpectedSource,
            expectedSourceRevision: sourceRevision,
            expectedTargetRevision: targetRoom?.revision,
            sortOrder: sortOrder
        )
        _ = try await mutate(
            relay: { auth in try await self.relayClient.assignMember(request, auth) },
            hostOperation: .assignMember(request),
            expectedSourceGeneration: expectedSourceGeneration
        )
        pendingBinds.removeAll { $0.hostID == hostID && $0.paneID == paneID }
    }

    /// Creates a new Room and moves `(hostID, paneID)` into it only if the Agent still
    /// belongs to `expectedSource` both before Room creation and during assignment.
    @discardableResult
    public func createRoomAndAssignMember(
        name: String,
        hostID: UUID,
        paneID: UUID,
        expectedSource: ExpectedMemberSource
    ) async throws -> WorkspaceRoom {
        let agentID = AgentID(hostID: hostID, paneID: paneID)
        let currentSource = snapshot.room(containing: agentID)
        guard currentSource?.id == expectedSource.roomID else {
            throw WorkspaceRoomError(
                code: .conflict,
                message: "This Agent was moved to another Room on another device."
            )
        }
        if expectedSource.roomID != nil, let expectedRevision = expectedSource.revision, currentSource?.revision != expectedRevision {
            throw WorkspaceRoomError(
                code: .conflict,
                message: "This Agent’s Room changed on another device. Try again."
            )
        }
        let created = try await createRoom(name: name)
        do {
            try await assignMember(
                hostID: hostID,
                paneID: paneID,
                to: created.id,
                expectedSource: expectedSource
            )
        } catch let error as WorkspaceRoomError {
            throw WorkspaceRoomError(
                code: error.code,
                message: "Created “\(created.name)”, but moving the Agent failed: \(error.message)",
                isBeforeSend: error.isBeforeSend
            )
        } catch {
            throw WorkspaceRoomError(
                code: .unavailable,
                message: "Created “\(created.name)”, but moving the Agent failed: \(error.localizedDescription)"
            )
        }
        return created
    }

    public func reorderRooms(_ orderedIDs: [UUID]) async throws {
        let request = ReorderWorkspaceRoomsRequest(
            orderedRoomIDs: orderedIDs,
            expectedSnapshotRevision: snapshot.revision
        )
        _ = try await mutate(
            relay: { auth in try await self.relayClient.reorder(request, auth) },
            hostOperation: .reorder(request)
        )
    }

    public func recordPendingBind(
        roomID: UUID,
        roomName: String,
        hostID: UUID,
        paneID: UUID,
        agentDisplayName: String,
        error: any Error
    ) {
        pendingBinds.removeAll { $0.hostID == hostID && $0.paneID == paneID }
        pendingBinds.append(
            PendingRoomAgentBind(
                roomID: roomID,
                roomName: roomName,
                hostID: hostID,
                paneID: paneID,
                agentDisplayName: agentDisplayName,
                lastError: error.localizedDescription
            )
        )
    }

    public func retryPendingBind(id: UUID) async throws {
        guard let pending = pendingBinds.first(where: { $0.id == id }) else { return }
        do {
            try await assignMember(
                hostID: pending.hostID,
                paneID: pending.paneID,
                to: pending.roomID,
                enforceCurrentSource: false
            )
        } catch {
            if let index = pendingBinds.firstIndex(where: { $0.id == id }) {
                pendingBinds[index] = PendingRoomAgentBind(
                    id: pending.id,
                    roomID: pending.roomID,
                    roomName: pending.roomName,
                    hostID: pending.hostID,
                    paneID: pending.paneID,
                    agentDisplayName: pending.agentDisplayName,
                    lastError: error.localizedDescription
                )
            }
            throw error
        }
    }

    public func dismissPendingBind(id: UUID) {
        pendingBinds.removeAll { $0.id == id }
    }

    public func room(containing agentID: AgentID) -> WorkspaceRoom? {
        snapshot.room(containing: agentID)
    }

    public func room(id: UUID) -> WorkspaceRoom? {
        snapshot.room(id: id)
    }

    /// True ONLY when a promotion failure is a definitive pre-send check or explicit server
    /// rejection proving the Room was NOT created (never true for post-send `.offline`/
    /// `.unavailable` or transport timeouts where the server may have committed) (#11).
    public static func isDefinitiveNonCommitPromotionError(_ error: Error) -> Bool {
        guard let roomError = error as? WorkspaceRoomError else { return false }
        if roomError.isBeforeSend {
            return true
        }
        switch roomError.code {
        case .limitExceeded,
             .invalidInput,
             .conflict,
             .unauthorized,
             .unsupported,
             .notFound:
            return true
        case .offline,
             .unavailable:
            return false
        }
    }

    // MARK: - Private Mutation & Cache

    private func mutate(
        relay: (RelayRoomsAuthContext) async throws -> WorkspaceRoomsResponse,
        hostOperation: ManageWorkspaceRooms.Operation,
        expectedSourceGeneration: UInt64? = nil
    ) async throws -> WorkspaceRoomsResponse {
        if let expectedSourceGeneration, sourceGeneration != expectedSourceGeneration {
            throw WorkspaceRoomError(
                code: .conflict,
                message: "Active Room storage changed while saving.",
                isBeforeSend: true
            )
        }
        let generation = sourceGeneration
        let currentSource = source
        guard currentSource != .unconfigured else {
            throw WorkspaceRoomError(
                code: .offline,
                message: "Configure a Relay account or Primary Host to manage Rooms.",
                isBeforeSend: true
            )
        }
        if isReadOnlyCache {
            throw WorkspaceRoomError(
                code: .offline,
                message: "Rooms are read-only while offline. Reconnect before making changes.",
                isBeforeSend: true
            )
        }
        freshnessClock &+= 1
        let requestEpoch = freshnessClock
        do {
            let response: WorkspaceRoomsResponse
            switch currentSource {
            case let .relayAccount(expectedAccountID, auth):
                let result = try await relay(auth.withExpectedAccountID(expectedAccountID))
                guard result.snapshot.accountID == nil || result.snapshot.accountID == expectedAccountID else {
                    throw WorkspaceRoomError(code: .unauthorized, message: "Relay credential belongs to a different account.")
                }
                response = result
            case let .primaryRemoteHost(pairID, hostID, _):
                guard let transport = remoteHostTransportProvider?(pairID) else {
                    isAuthoritativeOnline = false
                    throw WorkspaceRoomError(
                        code: .offline,
                        message: "Primary Room Host is offline.",
                        isBeforeSend: true
                    )
                }
                response = try await transport.execute(ManageWorkspaceRooms(hostOperation, expectedHostID: hostID))
            case let .localHost(hostID):
                guard let transport = localHostTransport else {
                    throw WorkspaceRoomError(
                        code: .unavailable,
                        message: "Local Room storage is unavailable.",
                        isBeforeSend: true
                    )
                }
                response = try await transport.execute(ManageWorkspaceRooms(hostOperation, expectedHostID: hostID))
            case .unconfigured:
                throw WorkspaceRoomError(
                    code: .offline,
                    message: "Rooms storage is not configured.",
                    isBeforeSend: true
                )
            }
            if let error = response.error {
                throw error
            }
            guard sourceGeneration == generation else {
                // The server already returned a committed response before our local source
                // switched. Report `.unavailable` (ambiguous/post-commit) rather than `.conflict`
                // so callers never roll back durable remote Notes pins for an already-created Room (#11).
                throw WorkspaceRoomError(code: .unavailable, message: "Active Room storage changed after saving.")
            }
            mutationEpoch &+= 1
            isAuthoritativeOnline = true
            hasCompletedAuthoritativeLoad = true
            lastError = nil
            if response.snapshot.revision >= snapshot.revision {
                snapshot = response.snapshot
                authoritativeSnapshotRequestEpoch = max(authoritativeSnapshotRequestEpoch, requestEpoch)
                if response.snapshot.revision >= pendingHintRevision {
                    pendingHintRevision = 0
                }
                saveCachedSnapshot(response.snapshot, for: currentSource)
                refreshCompletedEpoch &+= 1
                onNotesReconcileStateChanged?()
            }
            return response
        } catch let error as WorkspaceRoomError {
            if sourceGeneration == generation {
                if error.code == .unauthorized, case .relayAccount = currentSource {
                    invalidateUnauthorizedRelayAccount(error: error)
                } else {
                    if error.code == .offline || error.code == .unavailable || error.code == .unauthorized {
                        isAuthoritativeOnline = false
                    }
                    lastError = error.localizedDescription
                }
            }
            throw error
        } catch {
            if sourceGeneration == generation {
                isAuthoritativeOnline = false
                lastError = error.localizedDescription
            }
            throw WorkspaceRoomError(code: .offline, message: error.localizedDescription)
        }
    }

    private static func defaultHostScope(for source: WorkspaceRoomSource) -> WorkspaceRoomHostScope {
        switch source {
        case .unconfigured:
            .empty
        case .localHost,
             .primaryRemoteHost:
            .unrestricted
        case let .relayAccount(_, auth):
            if auth.role == "viewer", let pairID = auth.pairID {
                WorkspaceRoomHostScope(allowsLocalHost: false, allowedRemotePairIDs: [pairID])
            } else {
                WorkspaceRoomHostScope(allowsLocalHost: true, allowedRemotePairIDs: [])
            }
        }
    }

    private func persistedSourceFileURL() -> URL? {
        cacheDirectory?.appendingPathComponent("last-source.json")
    }

    private func pendingRemoteNoteUnpinsFileURL() -> URL? {
        cacheDirectory?.appendingPathComponent("pending-note-unpins.json")
    }

    private func restorePendingRemoteNoteUnpins() {
        guard
            let url = pendingRemoteNoteUnpinsFileURL(),
            let data = try? Data(contentsOf: url),
            let decoded = try? JSONDecoder().decode([PendingRemoteNoteUnpin].self, from: data) else {
            return
        }
        for entry in decoded where !storedPendingRemoteNoteUnpins.contains(entry) {
            storedPendingRemoteNoteUnpins.append(entry)
        }
    }

    private func savePendingRemoteNoteUnpins() {
        guard let url = pendingRemoteNoteUnpinsFileURL() else { return }
        if storedPendingRemoteNoteUnpins.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try JSONEncoder().encode(storedPendingRemoteNoteUnpins)
            try data.write(to: url, options: .atomic)
        } catch {
            // Persisting pending remote Note unpins is best-effort; in-memory queue still drains on reconnect.
        }
    }

    private func restoreLastPersistedSourceIfUnconfigured() {
        guard source == .unconfigured, let url = persistedSourceFileURL(), let data = try? Data(contentsOf: url) else {
            return
        }
        guard let persisted = try? JSONDecoder().decode(PersistedRoomSourceState.self, from: data) else {
            return
        }
        guard persisted.source != .unconfigured else { return }
        source = persisted.source
        hostScope = persisted.hostScope
        snapshot = loadCachedSnapshot(for: persisted.source) ?? WorkspaceRoomsSnapshot(accountID: persisted.source.accountID)
        authoritativeSnapshotRequestEpoch = 0
        hasCompletedAuthoritativeLoad = false
        if case .localHost = persisted.source {
            isAuthoritativeOnline = localHostTransport != nil
        } else {
            isAuthoritativeOnline = false
        }
    }

    private func savePersistedSource(_ state: PersistedRoomSourceState) {
        guard let url = persistedSourceFileURL() else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try JSONEncoder().encode(state)
            try data.write(to: url, options: .atomic)
        } catch {
            // Persisting last-known source metadata is best-effort.
        }
    }

    private func clearPersistedSource() {
        guard let url = persistedSourceFileURL() else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func invalidateUnauthorizedRelayAccount(error: WorkspaceRoomError) {
        resolutionGeneration &+= 1
        inFlightResolutionPairIDs = nil
        configureSource(.unconfigured)
        lastError = error.localizedDescription
    }

    private func cacheFileURL(for targetSource: WorkspaceRoomSource) -> URL? {
        guard let cacheDirectory else { return nil }
        let key = Data(targetSource.scopeKey.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return cacheDirectory.appendingPathComponent("rooms-\(key).json")
    }

    private func loadCachedSnapshot(for targetSource: WorkspaceRoomSource) -> WorkspaceRoomsSnapshot? {
        guard let url = cacheFileURL(for: targetSource), let data = try? Data(contentsOf: url) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let cached = try? decoder.decode(WorkspaceRoomsSnapshot.self, from: data) else {
            return nil
        }
        if let expectedAccount = targetSource.accountID, cached.accountID != expectedAccount {
            return nil
        }
        return cached
    }

    public static var defaultCacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("CtrlX/WorkspaceRooms", isDirectory: true)
    }

    private func saveCachedSnapshot(_ snapshot: WorkspaceRoomsSnapshot, for targetSource: WorkspaceRoomSource) {
        guard let url = cacheFileURL(for: targetSource) else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: .atomic)
        } catch {
            // Cache persistence is best-effort; authoritative state stays in memory and on server.
        }
    }
}

/// Resolves the authoritative `WorkspaceRoomSource` for both Mac and iOS without leaking
/// implicit hosted configuration into self-hosted deployments.
public enum WorkspaceRoomSourceResolver {
    public struct CredentialProbe: Equatable, Sendable {
        public let pairID: String?
        public let role: String?

        public init(pairID: String? = nil, role: String? = nil) {
            self.pairID = pairID
            self.role = role
        }
    }

    public struct RemoteHostCandidate: Equatable, Sendable {
        public let pairID: String
        public let hostID: UUID?
        public let hostName: String
        public let isConnected: Bool
        public let supportsWorkspaceRooms: Bool

        public init(
            pairID: String,
            hostID: UUID?,
            hostName: String,
            isConnected: Bool,
            supportsWorkspaceRooms: Bool
        ) {
            self.pairID = pairID
            self.hostID = hostID
            self.hostName = hostName
            self.isConnected = isConnected
            self.supportsWorkspaceRooms = supportsWorkspaceRooms
        }
    }

    public static func resolve(
        serverURL: String,
        credentialProbes: [CredentialProbe],
        preferredPrimaryPairID: String?,
        remoteHosts: [RemoteHostCandidate],
        localHostID: UUID?,
        previousSource: WorkspaceRoomSource,
        accessClient: RelayAccessClient
    ) async -> WorkspaceRoomSource {
        await resolveWithScope(
            serverURL: serverURL,
            credentialProbes: credentialProbes,
            preferredPrimaryPairID: preferredPrimaryPairID,
            remoteHosts: remoteHosts,
            localHostID: localHostID,
            previousSource: previousSource,
            previousScope: nil,
            accessClient: accessClient
        ).source
    }

    public static func resolveWithScope(
        serverURL: String,
        credentialProbes: [CredentialProbe],
        preferredPrimaryPairID: String?,
        remoteHosts: [RemoteHostCandidate],
        localHostID: UUID?,
        previousSource: WorkspaceRoomSource,
        previousScope: WorkspaceRoomHostScope?,
        accessClient: RelayAccessClient
    ) async -> WorkspaceRoomSourceResolution {
        let trimmedServer = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var detectedOpenRelay = false

        if !trimmedServer.isEmpty {
            struct MeteredAccountMatch {
                var auth: RelayRoomsAuthContext
                var allowsLocalHost: Bool
                var allowedRemotePairIDs: Set<String>
            }

            var orderedAccountIDs: [String] = []
            var matchesByAccount: [String: MeteredAccountMatch] = [:]
            var resolvedRemotePairIDs: Set<String> = []
            var detectedMeteredRelay = false
            var hadPreviousAccountTransientFailure = false

            let previousRelayAuth: RelayRoomsAuthContext? = if
                case let .relayAccount(_, auth) = previousSource,
                auth.server.caseInsensitiveCompare(trimmedServer) == .orderedSame {
                auth
            } else {
                nil
            }
            let isProbeRelevantToPreviousAccount: (CredentialProbe) -> Bool = { probe in
                guard let previousRelayAuth else { return false }
                if probe.role == previousRelayAuth.role, probe.pairID == previousRelayAuth.pairID {
                    return true
                }
                if probe.role == nil || probe.role == "host" {
                    return previousScope?.allowsLocalHost ?? (previousRelayAuth.role != "viewer")
                }
                if probe.role == "viewer", let pairID = probe.pairID {
                    return previousScope?.allowedRemotePairIDs?.contains(pairID) ?? false
                }
                return false
            }

            for probe in credentialProbes {
                do {
                    let status = try await accessClient.status(trimmedServer, probe.pairID, probe.role)
                    if status.metered {
                        detectedMeteredRelay = true
                        if let accountID = status.quota?.accountID ?? status.failure?.quota?.accountID {
                            let isLocalProbe = (probe.role == nil || probe.role == "host")
                            let remotePairID = probe.role == "viewer" ? probe.pairID : nil
                            if let remotePairID {
                                resolvedRemotePairIDs.insert(remotePairID)
                            }
                            if var existing = matchesByAccount[accountID] {
                                if isLocalProbe {
                                    existing.allowsLocalHost = true
                                    if probe.role == nil {
                                        existing.auth = RelayRoomsAuthContext(server: trimmedServer, pairID: nil, role: nil)
                                    }
                                }
                                if let remotePairID {
                                    existing.allowedRemotePairIDs.insert(remotePairID)
                                }
                                matchesByAccount[accountID] = existing
                            } else {
                                orderedAccountIDs.append(accountID)
                                matchesByAccount[accountID] = MeteredAccountMatch(
                                    auth: RelayRoomsAuthContext(
                                        server: trimmedServer,
                                        pairID: probe.pairID,
                                        role: probe.role
                                    ),
                                    allowsLocalHost: isLocalProbe,
                                    allowedRemotePairIDs: remotePairID.map { [$0] } ?? []
                                )
                            }
                        } else if status.failure?.code != .authenticationRequired && status.failure?.code != .accessDenied {
                            if isProbeRelevantToPreviousAccount(probe) {
                                hadPreviousAccountTransientFailure = true
                            }
                        }
                    } else {
                        detectedOpenRelay = true
                        break
                    }
                } catch {
                    if isProbeRelevantToPreviousAccount(probe) {
                        hadPreviousAccountTransientFailure = true
                    }
                    continue
                }
            }

            if
                !detectedOpenRelay,
                hadPreviousAccountTransientFailure,
                case let .relayAccount(previousAccount, previousAuth) = previousSource,
                previousAuth.server.caseInsensitiveCompare(trimmedServer) == .orderedSame,
                matchesByAccount[previousAccount] == nil {
                return WorkspaceRoomSourceResolution(
                    source: previousSource,
                    hostScope: previousScope ?? WorkspaceRoomHostScope(
                        allowsLocalHost: previousAuth.role != "viewer",
                        allowedRemotePairIDs: previousAuth.role == "viewer" ? previousAuth.pairID.map { [$0] } ?? [] : []
                    ),
                    probedRemotePairIDs: resolvedRemotePairIDs
                )
            }

            if !detectedOpenRelay, !orderedAccountIDs.isEmpty {
                let selectedAccountID: String = if
                    let previousAccount = previousSource.accountID,
                    matchesByAccount[previousAccount] != nil {
                    previousAccount
                } else if let localAccount = orderedAccountIDs.first(where: { matchesByAccount[$0]?.allowsLocalHost == true }) {
                    localAccount
                } else {
                    orderedAccountIDs[0]
                }
                if let match = matchesByAccount[selectedAccountID] {
                    return WorkspaceRoomSourceResolution(
                        source: .relayAccount(accountID: selectedAccountID, auth: match.auth),
                        hostScope: WorkspaceRoomHostScope(
                            allowsLocalHost: match.allowsLocalHost,
                            allowedRemotePairIDs: match.allowedRemotePairIDs
                        ),
                        probedRemotePairIDs: resolvedRemotePairIDs
                    )
                }
            }

            if !detectedOpenRelay, detectedMeteredRelay {
                return WorkspaceRoomSourceResolution(
                    source: .unconfigured,
                    hostScope: .empty,
                    probedRemotePairIDs: resolvedRemotePairIDs
                )
            }
        }

        if let preferredPrimaryPairID, let match = remoteHosts.first(where: { $0.pairID == preferredPrimaryPairID }) {
            let resolvedHostID = match.hostID ?? preservedHostID(for: match.pairID, from: previousSource)
            if let resolvedHostID {
                return WorkspaceRoomSourceResolution(
                    source: .primaryRemoteHost(pairID: match.pairID, hostID: resolvedHostID, hostName: match.hostName),
                    hostScope: .unrestricted
                )
            }
            return WorkspaceRoomSourceResolution(source: .unconfigured, hostScope: .empty)
        }

        if let localHostID {
            return WorkspaceRoomSourceResolution(
                source: .localHost(hostID: localHostID),
                hostScope: .unrestricted
            )
        }

        if
            case let .primaryRemoteHost(prevPairID, prevHostID, prevName) = previousSource,
            let matchingPaired = remoteHosts.first(where: { $0.pairID == prevPairID }) {
            return WorkspaceRoomSourceResolution(
                source: .primaryRemoteHost(
                    pairID: prevPairID,
                    hostID: matchingPaired.hostID ?? prevHostID,
                    hostName: matchingPaired.hostName.isEmpty ? prevName : matchingPaired.hostName
                ),
                hostScope: .unrestricted
            )
        }

        let sortedCandidates = remoteHosts.sorted { lhs, rhs in
            if lhs.supportsWorkspaceRooms != rhs.supportsWorkspaceRooms {
                return lhs.supportsWorkspaceRooms
            }
            if lhs.isConnected != rhs.isConnected {
                return lhs.isConnected
            }
            return lhs.pairID < rhs.pairID
        }
        for candidate in sortedCandidates {
            if let resolvedHostID = candidate.hostID ?? preservedHostID(for: candidate.pairID, from: previousSource) {
                return WorkspaceRoomSourceResolution(
                    source: .primaryRemoteHost(
                        pairID: candidate.pairID,
                        hostID: resolvedHostID,
                        hostName: candidate.hostName
                    ),
                    hostScope: .unrestricted
                )
            }
        }

        return WorkspaceRoomSourceResolution(source: .unconfigured, hostScope: .empty)
    }

    private static func preservedHostID(for pairID: String, from previousSource: WorkspaceRoomSource) -> UUID? {
        if case let .primaryRemoteHost(previousPairID, previousHostID, _) = previousSource, previousPairID == pairID {
            return previousHostID
        }
        return nil
    }
}

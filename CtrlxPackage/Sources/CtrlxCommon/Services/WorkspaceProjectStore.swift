import CtrlxNetworking
import Dependencies
import Foundation

/// Active backing source for `WorkspaceProjectStore`.
public enum WorkspaceProjectSource: Codable, Equatable, Hashable, Sendable {
    /// Metered Relay account storage (authoritative across all devices in the account).
    case relayAccount(accountID: String, auth: RelayProjectsAuthContext)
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

/// Account-scoped Host visibility for the active `WorkspaceProjectSource`.
///
/// In metered multi-account pairings, only the local Mac (when authenticated to the same
/// account) and remote paired Hosts whose viewer credential resolved to the same `accountID`
/// are eligible to appear in Project creation, move, routing, and cross-Host workflows.
/// In self-hosted `open` mode (`allowedRemotePairIDs == nil`), all paired Hosts are allowed.
public struct WorkspaceProjectHostScope: Codable, Equatable, Hashable, Sendable {
    public var allowsLocalHost: Bool
    /// `nil` means all paired remote Hosts are allowed (self-hosted `open` mode).
    /// Non-nil means only the listed `pairID`s belonging to the active Relay account are allowed.
    public var allowedRemotePairIDs: Set<String>?

    public init(allowsLocalHost: Bool = true, allowedRemotePairIDs: Set<String>? = nil) {
        self.allowsLocalHost = allowsLocalHost
        self.allowedRemotePairIDs = allowedRemotePairIDs
    }

    public static let unrestricted = WorkspaceProjectHostScope(allowsLocalHost: true, allowedRemotePairIDs: nil)
    public static let empty = WorkspaceProjectHostScope(allowsLocalHost: false, allowedRemotePairIDs: [])

    public func allowsRemoteHost(pairID: String) -> Bool {
        guard let allowedRemotePairIDs else { return true }
        return allowedRemotePairIDs.contains(pairID)
    }
}

public struct WorkspaceProjectSourceResolution: Equatable, Sendable {
    public let source: WorkspaceProjectSource
    public let hostScope: WorkspaceProjectHostScope
    /// Remote `pairID`s whose viewer credentials were definitively probed against the active Relay
    /// (whether admitted to the active account or rejected as belonging to another account).
    /// Pair IDs whose probes failed transiently are omitted so subsequent session updates retry them.
    public let probedRemotePairIDs: Set<String>

    public init(
        source: WorkspaceProjectSource,
        hostScope: WorkspaceProjectHostScope,
        probedRemotePairIDs: Set<String>? = nil
    ) {
        self.source = source
        self.hostScope = hostScope
        self.probedRemotePairIDs = probedRemotePairIDs ?? hostScope.allowedRemotePairIDs ?? []
    }
}

private struct PersistedProjectSourceState: Codable, Equatable, Sendable {
    let source: WorkspaceProjectSource
    let hostScope: WorkspaceProjectHostScope
}

/// Outcome of polling for a newly created/forked remote pane's durable identity
/// before binding it into a Project (#16). Distinguishes disconnect-after-create from
/// cancellation so Mac and iOS always surface explicit recovery feedback instead of
/// silently returning.
public enum RemoteProjectBindPollResult: Equatable, Sendable {
    case ready(hostID: UUID, paneID: UUID, displayName: String)
    case disconnected
    case timedOut
    case cancelled
}

public enum RemoteProjectBindPoller {
    @MainActor
    public static func poll(
        attempts: Int = 20,
        delay: Duration = .milliseconds(150),
        isConnected: @escaping @MainActor () -> Bool,
        lookup: @escaping @MainActor () -> (hostID: UUID, paneID: UUID, displayName: String)?,
        requestRefresh: @escaping @MainActor () async -> Void
    ) async -> RemoteProjectBindPollResult {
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
/// target Project failed (e.g. temporary offline/conflict). The Agent stays alive in Rooms
/// and the user can retry binding without creating a second Agent.
public struct PendingProjectAgentBind: Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let projectID: UUID
    public let projectName: String
    public let hostID: UUID
    public let paneID: UUID
    public let agentDisplayName: String
    public let lastError: String

    public init(
        id: UUID = UUID(),
        projectID: UUID,
        projectName: String,
        hostID: UUID,
        paneID: UUID,
        agentDisplayName: String,
        lastError: String
    ) {
        self.id = id
        self.projectID = projectID
        self.projectName = projectName
        self.hostID = hostID
        self.paneID = paneID
        self.agentDisplayName = agentDisplayName
        self.lastError = lastError
    }
}

/// Abstraction over local or remote Primary Host E2EE execution of `ManageWorkspaceProjects`.
public struct WorkspaceProjectHostTransport: Sendable {
    public var execute: @Sendable (ManageWorkspaceProjects) async throws -> WorkspaceProjectsResponse

    public init(execute: @escaping @Sendable (ManageWorkspaceProjects) async throws -> WorkspaceProjectsResponse) {
        self.execute = execute
    }

    @MainActor
    public static func remote(pairID: String, manager: ViewerConnectionManager) -> WorkspaceProjectHostTransport? {
        guard let connection = manager.connection(for: pairID), connection.isHostConnected else {
            return nil
        }
        guard connection.relayClient.hostSupportsWorkspaceProjects else {
            return nil
        }
        return WorkspaceProjectHostTransport { request in
            let result = await manager.sendCommand(request, paneId: "", hostId: pairID, timeout: 15)
            switch result {
            case let .success(response):
                if !response.success {
                    throw WorkspaceProjectError(
                        code: .unavailable,
                        message: response.error ?? "Primary Project Host failed to process the request."
                    )
                }
                guard let payload = response.workspaceProjects else {
                    throw WorkspaceProjectError(
                        code: .unsupported,
                        message: "Primary Project Host did not return a Projects payload."
                    )
                }
                return payload
            case let .failure(error):
                throw WorkspaceProjectError(code: .offline, message: error.localizedDescription)
            }
        }
    }
}

/// Unified `@MainActor @Observable` client store for Workspace Projects across Mac and iOS.
///
/// Enforces:
/// - Strict source/account generation fencing so late responses from an old account or
///   old Primary Host are discarded rather than contaminating the active cache.
/// - Read-only cached fallback when the authoritative Relay or Primary Host is offline,
///   blocking member mutations and cross-Host workflow starts until reconnected.
/// - Non-destructive retry tracking when Create/Fork succeeds but Project binding fails.
@MainActor
@Observable
public final class WorkspaceProjectStore {
    public private(set) var source: WorkspaceProjectSource = .unconfigured
    public private(set) var hostScope: WorkspaceProjectHostScope = .unrestricted
    public private(set) var probedRemotePairIDs: Set<String> = []
    public private(set) var snapshot = WorkspaceProjectsSnapshot()
    public private(set) var isAuthoritativeOnline = false
    public private(set) var isLoading = false
    public private(set) var lastError: String?
    public private(set) var pendingBinds: [PendingProjectAgentBind] = []

    /// True when the local Mac belongs to the active Project account/scope.
    public func allowsLocalHostForProjects() -> Bool {
        hostScope.allowsLocalHost
    }

    /// True when the paired remote Host `pairID` belongs to the active Project account/scope.
    public func allowsRemoteHost(pairID: String) -> Bool {
        hostScope.allowsRemoteHost(pairID: pairID)
    }

    /// True when `pairID` (`nil` for local Mac) belongs to the active Project account/scope.
    public func allowsProjectHost(pairID: String?) -> Bool {
        if let pairID {
            return allowsRemoteHost(pairID: pairID)
        }
        return allowsLocalHostForProjects()
    }

    /// True when the store has a live authoritative connection allowing Project mutations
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

    public var projects: [WorkspaceProject] {
        snapshot.projects
    }

    @ObservationIgnored
    @Dependency(RelayProjectsClient.self) private var relayClient

    @ObservationIgnored private var cacheDirectory: URL?
    @ObservationIgnored private var sourceGeneration: UInt64 = 0
    @ObservationIgnored private var resolutionGeneration: UInt64 = 0
    @ObservationIgnored private var inFlightResolutionPairIDs: (generation: UInt64, pairIDs: Set<String>)?
    @ObservationIgnored private var mutationEpoch: UInt64 = 0
    @ObservationIgnored private var localHostTransport: WorkspaceProjectHostTransport?
    @ObservationIgnored private var remoteHostTransportProvider: (@MainActor @Sendable (String) -> WorkspaceProjectHostTransport?)?
    @ObservationIgnored private var sourceResolver: (@MainActor @Sendable () async -> Void)?
    @ObservationIgnored private var isResolvingSource = false
    @ObservationIgnored private var pendingCredentialChanges = 0
    @ObservationIgnored private var preCredentialChangeRelayState: (source: WorkspaceProjectSource, hostScope: WorkspaceProjectHostScope)?
    @ObservationIgnored private var activeRefreshTask: Task<WorkspaceProjectsSnapshot?, Never>?
    @ObservationIgnored private var activeRefreshStartEpoch: UInt64 = 0
    @ObservationIgnored private var pendingHintRevision = 0
    @ObservationIgnored private var hintGeneration: UInt64 = 0

    public init(
        cacheDirectory: URL? = nil,
        localHostTransport: WorkspaceProjectHostTransport? = nil,
        remoteHostTransportProvider: (@MainActor @Sendable (String) -> WorkspaceProjectHostTransport?)? = nil
    ) {
        self.cacheDirectory = cacheDirectory
        self.localHostTransport = localHostTransport
        self.remoteHostTransportProvider = remoteHostTransportProvider
        restoreLastPersistedSourceIfUnconfigured()
    }

    public func configureCacheDirectory(_ directory: URL?) {
        cacheDirectory = directory
        restoreLastPersistedSourceIfUnconfigured()
    }

    public func configureTransports(
        localHost: WorkspaceProjectHostTransport?,
        remoteHostProvider: (@MainActor @Sendable (String) -> WorkspaceProjectHostTransport?)?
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
    /// Synchronously closes mutations, fences in-flight account responses, and blocks concurrent
    /// `refresh` / `resolveAndConfigure` calls from re-opening the old account while the new
    /// credential is being persisted (#12-1). No-op on `.localHost` / `.primaryRemoteHost` source.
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
    /// When `validatedAccountID` was verified by `validateKey` and saved successfully, seeds that
    /// account in read-only mode before re-resolution so an immediate post-save probe timeout keeps
    /// the target account read-only instead of falling back to writable `.localHost` or another
    /// paired account (#12-3). When saving failed (`validatedAccountID == nil`), restores the prior
    /// Relay account read-only so a concurrent timeout also avoids `.localHost` fallback.
    public func finishRelayCredentialChange(validatedAccountID: String?, serverURL: String) {
        guard pendingCredentialChanges > 0 else { return }
        pendingCredentialChanges -= 1
        guard pendingCredentialChanges == 0 else { return }
        let priorState = preCredentialChangeRelayState
        preCredentialChangeRelayState = nil

        let trimmedServer = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let accountID = validatedAccountID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !accountID.isEmpty,
           !trimmedServer.isEmpty {
            let nextSource = WorkspaceProjectSource.relayAccount(
                accountID: accountID,
                auth: RelayProjectsAuthContext(server: trimmedServer, pairID: nil, role: nil)
            )
            let preservedScope: WorkspaceProjectHostScope? = if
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

    /// Switches the authoritative Project source (e.g. account login/switch, Primary Host change,
    /// or fallback between hosted Relay and self-hosted Primary Host). Increments `sourceGeneration`
    /// so all in-flight responses from the previous source are unconditionally dropped.
    public func configureSource(
        _ nextSource: WorkspaceProjectSource,
        hostScope nextHostScope: WorkspaceProjectHostScope? = nil
    ) {
        let resolvedScope = nextHostScope ?? Self.defaultHostScope(for: nextSource)
        if nextSource == source {
            if hostScope != resolvedScope {
                hostScope = resolvedScope
                if nextSource != .unconfigured {
                    savePersistedSource(PersistedProjectSourceState(source: nextSource, hostScope: resolvedScope))
                }
            }
            return
        }
        sourceGeneration &+= 1
        mutationEpoch = 0
        pendingHintRevision = 0
        hintGeneration = 0
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        isLoading = false
        source = nextSource
        hostScope = resolvedScope
        probedRemotePairIDs = resolvedScope.allowedRemotePairIDs ?? []
        lastError = nil
        pendingBinds.removeAll()
        switch nextSource {
        case .unconfigured:
            snapshot = WorkspaceProjectsSnapshot()
            isAuthoritativeOnline = false
            clearPersistedSource()
        case .localHost:
            snapshot = loadCachedSnapshot(for: nextSource) ?? WorkspaceProjectsSnapshot()
            isAuthoritativeOnline = localHostTransport != nil
            savePersistedSource(PersistedProjectSourceState(source: nextSource, hostScope: resolvedScope))
        case .relayAccount,
             .primaryRemoteHost:
            // Load only the cache matching this exact account/source scope.
            snapshot = loadCachedSnapshot(for: nextSource) ?? WorkspaceProjectsSnapshot(accountID: nextSource.accountID)
            isAuthoritativeOnline = false
            savePersistedSource(PersistedProjectSourceState(source: nextSource, hostScope: resolvedScope))
        }
    }

    public func configureResolution(_ resolution: WorkspaceProjectSourceResolution) {
        configureSource(resolution.source, hostScope: resolution.hostScope)
        probedRemotePairIDs = resolution.probedRemotePairIDs
    }

    public func clearProbedRemotePairID(_ pairID: String) {
        probedRemotePairIDs.remove(pairID)
    }

    /// True when `pairID` has not yet been definitively probed against the active metered Relay
    /// account (e.g. newly paired or previous probe failed transiently) and no resolution already
    /// covering `pairID` is currently in flight.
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

    /// Generation-fenced helper shared by Mac and iOS: resolves the authoritative Project source
    /// and account host scope, discards stale out-of-order completions, updates `probedRemotePairIDs`
    /// only for probes that actually succeeded, and refreshes the snapshot.
    @discardableResult
    public func resolveAndConfigure(
        serverURL: String,
        credentialProbes: [WorkspaceProjectSourceResolver.CredentialProbe],
        preferredPrimaryPairID: String?,
        remoteHosts: [WorkspaceProjectSourceResolver.RemoteHostCandidate],
        localHostID: UUID?,
        accessClient: RelayAccessClient
    ) async -> WorkspaceProjectsSnapshot? {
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
        let resolution = await WorkspaceProjectSourceResolver.resolveWithScope(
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

    /// Handles a push/session-state revision hint from Relay WS (`projectsChanged`) or
    /// Primary Host `SessionStateMessage.workspaceProjectsRevision`.
    /// Ignores hints arriving from paired Hosts belonging to a different Relay account.
    public func handleRevisionHint(_ remoteRevision: Int, fromPairID pairID: String? = nil) {
        if let pairID {
            guard allowsRemoteHost(pairID: pairID) else { return }
        } else if case .relayAccount = source, !allowsLocalHostForProjects() {
            return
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

    /// Applies a `SessionStateMessage` update from a remote Host. When that Host is the
    /// active self-hosted Primary Host, triggers a refresh if its revision advanced or
    /// if the store was previously in read-only offline cache mode.
    public func handleRemoteHostSessionState(
        pairID: String,
        hostID: UUID?,
        hostName: String,
        supportsWorkspaceProjects: Bool,
        revision: Int?
    ) {
        guard case let .primaryRemoteHost(activePairID, activeHostID, _) = source, activePairID == pairID else {
            return
        }
        if let hostID, hostID != activeHostID {
            configureSource(.primaryRemoteHost(pairID: pairID, hostID: hostID, hostName: hostName))
        }
        guard supportsWorkspaceProjects else {
            isAuthoritativeOnline = false
            return
        }
        if let revision {
            handleRevisionHint(revision, fromPairID: pairID)
        } else if !isAuthoritativeOnline {
            Task { [weak self] in
                _ = await self?.refresh()
            }
        }
    }

    /// Immediately marks the store read-only when the active self-hosted Primary Host disconnects.
    public func handleRemoteHostDisconnected(pairID: String) {
        if case let .primaryRemoteHost(activePairID, _, _) = source, activePairID == pairID {
            isAuthoritativeOnline = false
        }
    }

    /// Applies a snapshot produced directly by this Mac's local `HostWorkspaceProjectStore`
    /// when a paired Viewer mutates Projects in self-hosted `open` mode.
    public func applyLocalHostSnapshot(_ fresh: WorkspaceProjectsSnapshot, hostID: UUID) {
        guard case let .localHost(activeHostID) = source, activeHostID == hostID else { return }
        if fresh.revision >= snapshot.revision {
            snapshot = fresh
            isAuthoritativeOnline = true
            lastError = nil
            saveCachedSnapshot(fresh, for: source)
        }
    }

    /// Fetches the latest authoritative snapshot from the active source.
    /// Returns the fresh snapshot when authoritative, or `nil` when offline/dropped.
    /// Enforces monotonic revision ordering so a slow refresh never overwrites a newer mutation.
    @discardableResult
    public func refresh(forceFresh: Bool = false) async -> WorkspaceProjectsSnapshot? {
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
            // #12-3: Allow user-initiated refresh (or fresh verification) after a 401/sign-out
            // to re-resolve the active Relay/Primary Host source without requiring an app restart.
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

        let task = Task<WorkspaceProjectsSnapshot?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            self.isLoading = true
            defer {
                if self.sourceGeneration == generation {
                    self.isLoading = false
                }
            }
            do {
                let fresh: WorkspaceProjectsSnapshot
                switch currentSource {
                case let .relayAccount(expectedAccountID, auth):
                    let loaded = try await self.relayClient.list(auth.withExpectedAccountID(expectedAccountID))
                    // Account fence: reject mismatched account responses even if token rotated mid-flight.
                    guard loaded.accountID == nil || loaded.accountID == expectedAccountID else {
                        throw WorkspaceProjectError(code: .unauthorized, message: "Relay credential belongs to a different account.")
                    }
                    fresh = loaded
                case let .primaryRemoteHost(pairID, hostID, _):
                    guard let transport = self.remoteHostTransportProvider?(pairID) else {
                        throw WorkspaceProjectError(code: .offline, message: "Primary Project Host is offline.")
                    }
                    let reply = try await transport.execute(ManageWorkspaceProjects(.list, expectedHostID: hostID))
                    if let error = reply.error { throw error }
                    fresh = reply.snapshot
                case let .localHost(hostID):
                    guard let transport = self.localHostTransport else {
                        throw WorkspaceProjectError(code: .unavailable, message: "Local Project storage is unavailable.")
                    }
                    let reply = try await transport.execute(ManageWorkspaceProjects(.list, expectedHostID: hostID))
                    if let error = reply.error { throw error }
                    fresh = reply.snapshot
                case .unconfigured:
                    return nil
                }
                guard self.sourceGeneration == generation else { return nil }
                self.isAuthoritativeOnline = true
                self.lastError = nil
                // Monotonic revision fence (#13): never regress memory or disk cache when a newer
                // mutation (or newer refresh) committed while this read was in flight.
                if fresh.revision >= self.snapshot.revision {
                    self.snapshot = fresh
                    self.saveCachedSnapshot(fresh, for: currentSource)
                    return fresh
                }
                return self.snapshot
            } catch let error as WorkspaceProjectError {
                guard self.sourceGeneration == generation else { return nil }
                if error.code == .unauthorized, case .relayAccount = currentSource {
                    // #12: Transition signed-out Relay account to `.unconfigured` so in-flight
                    // reads/writes are fenced by `sourceGeneration` and re-auth re-persists source.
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
        // #13: Only follow up when a higher revision hint arrived *while* this refresh was
        // already in flight and the server response did not yet include that revision.
        if result != nil, hintGeneration != startHintGeneration, pendingHintRevision > snapshot.revision {
            return await refresh(forceFresh: true)
        }
        if snapshot.revision >= pendingHintRevision {
            pendingHintRevision = 0
        }
        return result
    }

    /// Requires a live, freshly verified snapshot from the authoritative source (used before
    /// starting or saving a cross-Host Project Workflow so stale offline caches can never authorize it).
    public func verifyFreshMembership(
        projectID: UUID,
        requiredAgents: [AgentID]
    ) async throws -> WorkspaceProject {
        guard let fresh = await refresh(forceFresh: true) else {
            throw WorkspaceProjectError(
                code: .offline,
                message: "Cannot verify Project membership while offline. Reconnect to start a cross-Host workflow."
            )
        }
        guard let project = fresh.project(id: projectID) else {
            throw WorkspaceProjectError(code: .notFound, message: "This Project no longer exists.")
        }
        for agentID in requiredAgents where !project.contains(agentID: agentID) {
            throw WorkspaceProjectError(
                code: .conflict,
                message: "All participating Agents must belong to Project \"\(project.name)\"."
            )
        }
        return project
    }

    public func createProject(
        name: String,
        emoji: String? = nil,
        color: String? = nil
    ) async throws -> WorkspaceProject {
        let request = CreateWorkspaceProjectRequest(name: name, emoji: emoji, color: color)
        let response = try await mutate(
            relay: { auth in try await self.relayClient.create(request, auth) },
            hostOperation: .create(request)
        )
        guard let created = response.project ?? response.snapshot.projects.last else {
            throw WorkspaceProjectError(code: .unavailable, message: "Project was not returned after creation.")
        }
        return created
    }

    public func updateProject(
        id: UUID,
        name: String? = nil,
        emoji: String? = nil,
        clearEmoji: Bool? = nil,
        color: String? = nil,
        clearColor: Bool? = nil,
        sortOrder: Int? = nil,
        expectedRevision: Int
    ) async throws -> WorkspaceProject {
        let request = UpdateWorkspaceProjectRequest(
            name: name,
            emoji: emoji,
            clearEmoji: clearEmoji,
            color: color,
            clearColor: clearColor,
            sortOrder: sortOrder,
            expectedRevision: expectedRevision
        )
        let response = try await mutate(
            relay: { auth in try await self.relayClient.update(id, request, auth) },
            hostOperation: .update(projectID: id, request)
        )
        guard let updated = response.project ?? response.snapshot.project(id: id) else {
            throw WorkspaceProjectError(code: .notFound, message: "This Project no longer exists.")
        }
        return updated
    }

    /// Deletes the Project and detaches its members. Never kills any underlying Agent process.
    public func deleteProject(id: UUID, expectedRevision: Int? = nil) async throws {
        _ = try await mutate(
            relay: { auth in try await self.relayClient.delete(id, expectedRevision, auth) },
            hostOperation: .delete(projectID: id, expectedRevision: expectedRevision)
        )
        pendingBinds.removeAll { $0.projectID == id }
    }

    /// Atomically assigns or moves `(hostID, paneID)` to `targetProjectID` (or `nil` to unassign),
    /// checking expected source/target revisions when supplied.
    public func assignMember(
        hostID: UUID,
        paneID: UUID,
        to targetProjectID: UUID?,
        sortOrder: Int? = nil,
        enforceCurrentSource: Bool = true
    ) async throws {
        let agentID = AgentID(hostID: hostID, paneID: paneID)
        let currentSource = snapshot.project(containing: agentID)
        let targetProject = targetProjectID.flatMap { snapshot.project(id: $0) }
        let request = AssignWorkspaceProjectMemberRequest(
            hostID: hostID,
            paneID: paneID,
            targetProjectID: targetProjectID,
            expectedSourceProjectID: currentSource?.id,
            hasExpectedSourceProject: enforceCurrentSource,
            expectedSourceRevision: currentSource?.revision,
            expectedTargetRevision: targetProject?.revision,
            sortOrder: sortOrder
        )
        _ = try await mutate(
            relay: { auth in try await self.relayClient.assignMember(request, auth) },
            hostOperation: .assignMember(request)
        )
        pendingBinds.removeAll { $0.hostID == hostID && $0.paneID == paneID }
    }

    public func reorderProjects(_ orderedIDs: [UUID]) async throws {
        let request = ReorderWorkspaceProjectsRequest(
            orderedProjectIDs: orderedIDs,
            expectedSnapshotRevision: snapshot.revision
        )
        _ = try await mutate(
            relay: { auth in try await self.relayClient.reorder(request, auth) },
            hostOperation: .reorder(request)
        )
    }

    /// Records a newly created/forked Agent whose Project bind failed so the user can retry
    /// binding without recreating the Agent (which stays live in Rooms).
    public func recordPendingBind(
        projectID: UUID,
        projectName: String,
        hostID: UUID,
        paneID: UUID,
        agentDisplayName: String,
        error: any Error
    ) {
        pendingBinds.removeAll { $0.hostID == hostID && $0.paneID == paneID }
        pendingBinds.append(
            PendingProjectAgentBind(
                projectID: projectID,
                projectName: projectName,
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
                to: pending.projectID,
                enforceCurrentSource: false
            )
        } catch {
            if let index = pendingBinds.firstIndex(where: { $0.id == id }) {
                pendingBinds[index] = PendingProjectAgentBind(
                    id: pending.id,
                    projectID: pending.projectID,
                    projectName: pending.projectName,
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

    public func project(containing agentID: AgentID) -> WorkspaceProject? {
        snapshot.project(containing: agentID)
    }

    public func project(id: UUID) -> WorkspaceProject? {
        snapshot.project(id: id)
    }

    // MARK: - Private Mutation & Cache

    private func mutate(
        relay: (RelayProjectsAuthContext) async throws -> WorkspaceProjectsResponse,
        hostOperation: ManageWorkspaceProjects.Operation
    ) async throws -> WorkspaceProjectsResponse {
        let generation = sourceGeneration
        let currentSource = source
        guard currentSource != .unconfigured else {
            throw WorkspaceProjectError(code: .offline, message: "Configure a Relay account or Primary Host to manage Projects.")
        }
        if isReadOnlyCache {
            throw WorkspaceProjectError(
                code: .offline,
                message: "Projects are read-only while offline. Reconnect before making changes."
            )
        }
        do {
            let response: WorkspaceProjectsResponse
            switch currentSource {
            case let .relayAccount(expectedAccountID, auth):
                let result = try await relay(auth.withExpectedAccountID(expectedAccountID))
                guard result.snapshot.accountID == nil || result.snapshot.accountID == expectedAccountID else {
                    throw WorkspaceProjectError(code: .unauthorized, message: "Relay credential belongs to a different account.")
                }
                response = result
            case let .primaryRemoteHost(pairID, hostID, _):
                guard let transport = remoteHostTransportProvider?(pairID) else {
                    isAuthoritativeOnline = false
                    throw WorkspaceProjectError(code: .offline, message: "Primary Project Host is offline.")
                }
                response = try await transport.execute(ManageWorkspaceProjects(hostOperation, expectedHostID: hostID))
            case let .localHost(hostID):
                guard let transport = localHostTransport else {
                    throw WorkspaceProjectError(code: .unavailable, message: "Local Project storage is unavailable.")
                }
                response = try await transport.execute(ManageWorkspaceProjects(hostOperation, expectedHostID: hostID))
            case .unconfigured:
                throw WorkspaceProjectError(code: .offline, message: "Projects storage is not configured.")
            }
            if let error = response.error {
                throw error
            }
            guard sourceGeneration == generation else {
                throw WorkspaceProjectError(code: .conflict, message: "Active Project account changed while saving.")
            }
            mutationEpoch &+= 1
            isAuthoritativeOnline = true
            lastError = nil
            if response.snapshot.revision >= snapshot.revision {
                snapshot = response.snapshot
                saveCachedSnapshot(response.snapshot, for: currentSource)
            }
            return response
        } catch let error as WorkspaceProjectError {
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
            throw WorkspaceProjectError(code: .offline, message: error.localizedDescription)
        }
    }

    private static func defaultHostScope(for source: WorkspaceProjectSource) -> WorkspaceProjectHostScope {
        switch source {
        case .unconfigured:
            .empty
        case .localHost,
             .primaryRemoteHost:
            .unrestricted
        case let .relayAccount(_, auth):
            if auth.role == "viewer", let pairID = auth.pairID {
                WorkspaceProjectHostScope(allowsLocalHost: false, allowedRemotePairIDs: [pairID])
            } else {
                WorkspaceProjectHostScope(allowsLocalHost: true, allowedRemotePairIDs: [])
            }
        }
    }

    private func persistedSourceFileURL() -> URL? {
        cacheDirectory?.appendingPathComponent("last-source.json")
    }

    private func restoreLastPersistedSourceIfUnconfigured() {
        guard source == .unconfigured, let url = persistedSourceFileURL(), let data = try? Data(contentsOf: url) else {
            return
        }
        guard let persisted = try? JSONDecoder().decode(PersistedProjectSourceState.self, from: data) else {
            return
        }
        guard persisted.source != .unconfigured else { return }
        source = persisted.source
        hostScope = persisted.hostScope
        snapshot = loadCachedSnapshot(for: persisted.source) ?? WorkspaceProjectsSnapshot(accountID: persisted.source.accountID)
        // Cold start from persisted source is read-only until live verification succeeds
        // (unless localHost transport is already live for a localHost source).
        if case .localHost = persisted.source {
            isAuthoritativeOnline = localHostTransport != nil
        } else {
            isAuthoritativeOnline = false
        }
    }

    private func savePersistedSource(_ state: PersistedProjectSourceState) {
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

    private func invalidateUnauthorizedRelayAccount(error: WorkspaceProjectError) {
        resolutionGeneration &+= 1
        inFlightResolutionPairIDs = nil
        configureSource(.unconfigured)
        lastError = error.localizedDescription
    }

    private func cacheFileURL(for targetSource: WorkspaceProjectSource) -> URL? {
        guard let cacheDirectory else { return nil }
        let key = Data(targetSource.scopeKey.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return cacheDirectory.appendingPathComponent("projects-\(key).json")
    }

    private func loadCachedSnapshot(for targetSource: WorkspaceProjectSource) -> WorkspaceProjectsSnapshot? {
        guard let url = cacheFileURL(for: targetSource), let data = try? Data(contentsOf: url) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let cached = try? decoder.decode(WorkspaceProjectsSnapshot.self, from: data) else {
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
        return base.appendingPathComponent("CtrlX/WorkspaceProjects", isDirectory: true)
    }

    private func saveCachedSnapshot(_ snapshot: WorkspaceProjectsSnapshot, for targetSource: WorkspaceProjectSource) {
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

/// Resolves the authoritative `WorkspaceProjectSource` for both Mac and iOS without leaking
/// implicit hosted configuration into self-hosted deployments.
public enum WorkspaceProjectSourceResolver {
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
        public let supportsWorkspaceProjects: Bool

        public init(
            pairID: String,
            hostID: UUID?,
            hostName: String,
            isConnected: Bool,
            supportsWorkspaceProjects: Bool
        ) {
            self.pairID = pairID
            self.hostID = hostID
            self.hostName = hostName
            self.isConnected = isConnected
            self.supportsWorkspaceProjects = supportsWorkspaceProjects
        }
    }

    public static func resolve(
        serverURL: String,
        credentialProbes: [CredentialProbe],
        preferredPrimaryPairID: String?,
        remoteHosts: [RemoteHostCandidate],
        localHostID: UUID?,
        previousSource: WorkspaceProjectSource,
        accessClient: RelayAccessClient
    ) async -> WorkspaceProjectSource {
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
        previousSource: WorkspaceProjectSource,
        previousScope: WorkspaceProjectHostScope?,
        accessClient: RelayAccessClient
    ) async -> WorkspaceProjectSourceResolution {
        let trimmedServer = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var detectedOpenRelay = false

        if !trimmedServer.isEmpty {
            struct MeteredAccountMatch {
                var auth: RelayProjectsAuthContext
                var allowsLocalHost: Bool
                var allowedRemotePairIDs: Set<String>
            }

            var orderedAccountIDs: [String] = []
            var matchesByAccount: [String: MeteredAccountMatch] = [:]
            var resolvedRemotePairIDs: Set<String> = []
            var detectedMeteredRelay = false
            var hadPreviousAccountTransientFailure = false

            let previousRelayAuth: RelayProjectsAuthContext? = if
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
                                        existing.auth = RelayProjectsAuthContext(server: trimmedServer, pairID: nil, role: nil)
                                    }
                                }
                                if let remotePairID {
                                    existing.allowedRemotePairIDs.insert(remotePairID)
                                }
                                matchesByAccount[accountID] = existing
                            } else {
                                orderedAccountIDs.append(accountID)
                                matchesByAccount[accountID] = MeteredAccountMatch(
                                    auth: RelayProjectsAuthContext(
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

            // #12: When a credential belonging to the active Relay account failed transiently while
            // another paired account succeeded (or all probes failed offline), preserve the active
            // account in read-only offline cache. Definitive auth failures (401/403 with zero
            // transient errors on the active account) MUST NOT keep signed-out Projects visible.
            if
                !detectedOpenRelay,
                hadPreviousAccountTransientFailure,
                case let .relayAccount(previousAccount, previousAuth) = previousSource,
                previousAuth.server.caseInsensitiveCompare(trimmedServer) == .orderedSame,
                matchesByAccount[previousAccount] == nil {
                return WorkspaceProjectSourceResolution(
                    source: previousSource,
                    hostScope: previousScope ?? WorkspaceProjectHostScope(
                        allowsLocalHost: previousAuth.role != "viewer",
                        allowedRemotePairIDs: previousAuth.role == "viewer" ? previousAuth.pairID.map { [$0] } ?? [] : []
                    ),
                    probedRemotePairIDs: resolvedRemotePairIDs
                )
            }

            if !detectedOpenRelay, !orderedAccountIDs.isEmpty {
                // Prefer preserving the active account when still valid, otherwise prefer the
                // local Mac's own account, otherwise the first discovered account.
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
                    return WorkspaceProjectSourceResolution(
                        source: .relayAccount(accountID: selectedAccountID, auth: match.auth),
                        hostScope: WorkspaceProjectHostScope(
                            allowsLocalHost: match.allowsLocalHost,
                            allowedRemotePairIDs: match.allowedRemotePairIDs
                        ),
                        probedRemotePairIDs: resolvedRemotePairIDs
                    )
                }
            }

            // #12: Metered Relay definitively rejected all credentials (no transient failures and
            // no other valid account) — clear to `.unconfigured` instead of preserving signed-out
            // cache or silently falling through to a divergent writable `.localHost`.
            if !detectedOpenRelay, detectedMeteredRelay {
                return WorkspaceProjectSourceResolution(
                    source: .unconfigured,
                    hostScope: .empty,
                    probedRemotePairIDs: resolvedRemotePairIDs
                )
            }
        }

        // Self-hosted `open` Relay mode or standalone Mac without a metered Relay account.
        if let preferredPrimaryPairID, let match = remoteHosts.first(where: { $0.pairID == preferredPrimaryPairID }) {
            let resolvedHostID = match.hostID ?? preservedHostID(for: match.pairID, from: previousSource)
            if let resolvedHostID {
                return WorkspaceProjectSourceResolution(
                    source: .primaryRemoteHost(pairID: match.pairID, hostID: resolvedHostID, hostName: match.hostName),
                    hostScope: .unrestricted
                )
            }
            // User explicitly designated a remote Primary Host that has never connected on this
            // device yet — stay unconfigured (read-only) rather than creating a divergent local store.
            return WorkspaceProjectSourceResolution(source: .unconfigured, hostScope: .empty)
        }

        if let localHostID {
            return WorkspaceProjectSourceResolution(
                source: .localHost(hostID: localHostID),
                hostScope: .unrestricted
            )
        }

        // iOS / viewer-only device in self-hosted `open` mode: preserve the previously selected
        // remote Primary Host when still paired (even if offline at cold start) so cached Projects
        // remain visible read-only instead of flipping to another Host.
        if
            case let .primaryRemoteHost(prevPairID, prevHostID, prevName) = previousSource,
            let matchingPaired = remoteHosts.first(where: { $0.pairID == prevPairID }) {
            return WorkspaceProjectSourceResolution(
                source: .primaryRemoteHost(
                    pairID: prevPairID,
                    hostID: matchingPaired.hostID ?? prevHostID,
                    hostName: matchingPaired.hostName.isEmpty ? prevName : matchingPaired.hostName
                ),
                hostScope: .unrestricted
            )
        }

        // Otherwise pick the first paired Host with a known Host UUID (preferring one that is
        // connected and supports Projects).
        let sortedCandidates = remoteHosts.sorted { lhs, rhs in
            if lhs.supportsWorkspaceProjects != rhs.supportsWorkspaceProjects {
                return lhs.supportsWorkspaceProjects
            }
            if lhs.isConnected != rhs.isConnected {
                return lhs.isConnected
            }
            return lhs.pairID < rhs.pairID
        }
        for candidate in sortedCandidates {
            if let resolvedHostID = candidate.hostID ?? preservedHostID(for: candidate.pairID, from: previousSource) {
                return WorkspaceProjectSourceResolution(
                    source: .primaryRemoteHost(
                        pairID: candidate.pairID,
                        hostID: resolvedHostID,
                        hostName: candidate.hostName
                    ),
                    hostScope: .unrestricted
                )
            }
        }

        return WorkspaceProjectSourceResolution(source: .unconfigured, hostScope: .empty)
    }

    private static func preservedHostID(for pairID: String, from previousSource: WorkspaceProjectSource) -> UUID? {
        if case let .primaryRemoteHost(previousPairID, previousHostID, _) = previousSource, previousPairID == pairID {
            return previousHostID
        }
        return nil
    }
}

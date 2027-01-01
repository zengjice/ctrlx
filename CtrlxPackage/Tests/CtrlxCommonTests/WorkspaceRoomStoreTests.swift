import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@Suite("WorkspaceRoomStore & Source Resolution")
@MainActor
struct WorkspaceRoomStoreTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func tempCacheDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-proj-cache-\(UUID().uuidString)")
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        condition: @escaping @Sendable () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out waiting for async project store condition.")
    }

    @Test("Offline read-only cache displays projects while blocking mutations and fresh workflow verification")
    func offlineReadOnlyCache() async {
        let cacheDir = tempCacheDir()
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let projectID = UUID()
        let hostA = UUID()
        let paneA = UUID()
        let initialSnapshot = WorkspaceRoomsSnapshot(
            accountID: "acct-1",
            revision: 3,
            rooms: [
                WorkspaceRoom(
                    id: projectID,
                    name: "Payments",
                    revision: 1,
                    members: [WorkspaceRoomMember(hostID: hostA, paneID: paneA)]
                ),
            ]
        )
        let auth = RelayRoomsAuthContext(server: "https://relay.example.com")
        let source = WorkspaceRoomSource.relayAccount(accountID: "acct-1", auth: auth)

        // First launch online populates cache
        await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in initialSnapshot },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: initialSnapshot) },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: initialSnapshot) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: initialSnapshot) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: initialSnapshot) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: initialSnapshot) }
            )
        } operation: {
            let store = WorkspaceRoomStore(cacheDirectory: cacheDir)
            store.configureSource(source)
            let loaded = await store.refresh()
            #expect(loaded?.rooms.map(\.name) == ["Payments"])
            #expect(store.isAuthoritativeOnline)
            #expect(store.canMutate)
        }

        // Second launch offline reads cache but marks read-only and blocks mutations + fresh verification
        await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in throw WorkspaceRoomError(code: .offline, message: "No network") },
                create: { _, _ in throw WorkspaceRoomError(code: .offline, message: "No network") },
                update: { _, _, _ in throw WorkspaceRoomError(code: .offline, message: "No network") },
                delete: { _, _, _ in throw WorkspaceRoomError(code: .offline, message: "No network") },
                assignMember: { _, _ in throw WorkspaceRoomError(code: .offline, message: "No network") },
                reorder: { _, _ in throw WorkspaceRoomError(code: .offline, message: "No network") }
            )
        } operation: {
            let store = WorkspaceRoomStore(cacheDirectory: cacheDir)
            store.configureSource(source)
            #expect(store.rooms.map(\.name) == ["Payments"])
            #expect(store.isReadOnlyCache)
            #expect(!store.canMutate)

            await #expect(throws: WorkspaceRoomError.self) {
                _ = try await store.createRoom(name: "Blocked")
            }
            await #expect(throws: WorkspaceRoomError.self) {
                _ = try await store.verifyFreshMembership(
                    roomID: projectID,
                    requiredAgents: [AgentID(hostID: hostA, paneID: paneA)]
                )
            }
        }
    }

    @Test("Switching account drops late responses from the previous account via generation fencing")
    func accountSwitchFencesLateResponses() async throws {
        let authA = RelayRoomsAuthContext(server: "https://relay.example.com")
        let sourceA = WorkspaceRoomSource.relayAccount(accountID: "acct-A", auth: authA)
        let sourceB = WorkspaceRoomSource.relayAccount(accountID: "acct-B", auth: authA)

        let snapA = WorkspaceRoomsSnapshot(
            accountID: "acct-A",
            revision: 5,
            rooms: [WorkspaceRoom(name: "Secret A")]
        )
        let snapB = WorkspaceRoomsSnapshot(
            accountID: "acct-B",
            revision: 1,
            rooms: [WorkspaceRoom(name: "Clean B")]
        )

        let releaseA = AsyncStream<Void>.makeStream()
        defer { releaseA.continuation.finish() }
        let startedA = LockIsolated(false)
        let callCount = LockIsolated(0)

        try await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in
                    let n = callCount.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    if n == 1 {
                        startedA.setValue(true)
                        for await _ in releaseA.stream {
                            break
                        }
                        return snapA
                    }
                    return snapB
                },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: snapB) },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapB) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapB) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: snapB) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: snapB) }
            )
        } operation: {
            let store = WorkspaceRoomStore()
            store.configureSource(sourceA)
            let refreshA = Task { await store.refresh() }

            try await waitUntil { startedA.value }
            // Switch to account B before account A's refresh returns
            store.configureSource(sourceB)
            let loadedB = await store.refresh()
            #expect(loadedB?.rooms.map(\.name) == ["Clean B"])

            // Release late response from account A — must be ignored
            releaseA.continuation.yield()
            releaseA.continuation.finish()
            let droppedA = await refreshA.value
            #expect(droppedA == nil)
            #expect(store.rooms.map(\.name) == ["Clean B"])
            #expect(store.snapshot.accountID == "acct-B")
        }
    }

    @Test("PendingRoomAgentBind records failed post-create bind and clears after retry succeeds")
    func pendingBindRetryClearsEntry() async throws {
        let projectID = UUID()
        let hostID = UUID()
        let paneID = UUID()
        let initial = WorkspaceRoomsSnapshot(
            revision: 1,
            rooms: [WorkspaceRoom(id: projectID, name: "Infra", revision: 1)]
        )
        let afterAssign = WorkspaceRoomsSnapshot(
            revision: 2,
            rooms: [
                WorkspaceRoom(
                    id: projectID,
                    name: "Infra",
                    revision: 2,
                    members: [WorkspaceRoomMember(hostID: hostID, paneID: paneID)]
                ),
            ]
        )

        let transport = WorkspaceRoomHostTransport { request in
            switch request.operation {
            case .list:
                WorkspaceRoomsResponse(hostID: hostID, snapshot: initial)
            case .assignMember:
                WorkspaceRoomsResponse(hostID: hostID, snapshot: afterAssign, room: afterAssign.rooms.first)
            default:
                WorkspaceRoomsResponse(hostID: hostID, snapshot: initial)
            }
        }
        let store = WorkspaceRoomStore(localHostTransport: transport)
        store.configureSource(.localHost(hostID: hostID))
        _ = await store.refresh()

        store.recordPendingBind(
            roomID: projectID,
            roomName: "Infra",
            hostID: hostID,
            paneID: paneID,
            agentDisplayName: "codex-1",
            error: WorkspaceRoomError(code: .offline, message: "Temporary disconnect")
        )
        #expect(store.pendingBinds.count == 1)
        let pendingID = try #require(store.pendingBinds.first?.id)

        try await store.retryPendingBind(id: pendingID)
        #expect(store.pendingBinds.isEmpty)
        #expect(store.room(containing: AgentID(hostID: hostID, paneID: paneID))?.id == projectID)
    }

    @Test("WorkspaceRoomSourceResolver selects metered Relay, self-hosted Primary Host, or local Host cleanly")
    func sourceResolverModes() async {
        let localHostID = UUID()
        let remoteHostID = UUID()
        let quota = RelayQuotaStatus(
            accountID: "acct-hosted",
            accountName: "hosted",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )

        // Metered Relay selects .relayAccount
        let meteredClient = RelayAccessClient(
            status: { _, _, _ in RelayAccessStatus(metered: true, quota: quota) },
            removePair: { _, _, _ in },
            validateKey: { _, _ in RelayAccessStatus(metered: true, quota: quota) }
        )
        let metered = await WorkspaceRoomSourceResolver.resolve(
            serverURL: "https://relay.ctrlx.io",
            credentialProbes: [.init()],
            preferredPrimaryPairID: nil,
            remoteHosts: [],
            localHostID: localHostID,
            previousSource: .unconfigured,
            accessClient: meteredClient
        )
        #expect(metered.accountID == "acct-hosted")

        // Open self-hosted Relay selects preferred remote Primary Host when configured, else localHost
        let openClient = RelayAccessClient(
            status: { _, _, _ in RelayAccessStatus(metered: false) },
            removePair: { _, _, _ in },
            validateKey: { _, _ in RelayAccessStatus(metered: false) }
        )
        let primaryRemote = await WorkspaceRoomSourceResolver.resolve(
            serverURL: "https://selfhosted.local",
            credentialProbes: [.init()],
            preferredPrimaryPairID: "pair-mac-mini",
            remoteHosts: [
                .init(
                    pairID: "pair-mac-mini",
                    hostID: remoteHostID,
                    hostName: "Mac mini",
                    isConnected: true,
                    supportsWorkspaceRooms: true
                ),
            ],
            localHostID: localHostID,
            previousSource: .unconfigured,
            accessClient: openClient
        )
        #expect(primaryRemote == .primaryRemoteHost(pairID: "pair-mac-mini", hostID: remoteHostID, hostName: "Mac mini"))

        let localFallback = await WorkspaceRoomSourceResolver.resolve(
            serverURL: "https://selfhosted.local",
            credentialProbes: [.init()],
            preferredPrimaryPairID: nil,
            remoteHosts: [],
            localHostID: localHostID,
            previousSource: .unconfigured,
            accessClient: openClient
        )
        #expect(localFallback == .localHost(hostID: localHostID))
    }

    @Test("Offline cold start restores persisted Relay account or Primary Host as read-only cache without falling back to writable localHost (#11)")
    func offlineColdStartPreservesReadOnlySource() async {
        let cacheDir = tempCacheDir()
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let localHostID = UUID()
        let projectID = UUID()
        let auth = RelayRoomsAuthContext(server: "https://relay.ctrlx.io")
        let source = WorkspaceRoomSource.relayAccount(accountID: "acct-cold", auth: auth)
        let snap = WorkspaceRoomsSnapshot(
            accountID: "acct-cold",
            revision: 4,
            rooms: [WorkspaceRoom(id: projectID, name: "Cached Cloud Project", revision: 2)]
        )

        // Session 1 (online): populates both snapshot cache and `last-source.json`
        await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in snap },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: snap) },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: snap) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: snap) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: snap) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: snap) }
            )
        } operation: {
            let store = WorkspaceRoomStore(cacheDirectory: cacheDir)
            store.configureSource(
                source,
                hostScope: WorkspaceRoomHostScope(allowsLocalHost: true, allowedRemotePairIDs: ["pair-a"])
            )
            let loaded = await store.refresh()
            #expect(loaded?.rooms.map(\.name) == ["Cached Cloud Project"])
        }

        // Session 2 (cold start while completely offline): must restore `.relayAccount` read-only cache,
        // NOT fall through to writable `.localHost`!
        let offlineAccess = RelayAccessClient(
            status: { _, _, _ in throw URLError(.notConnectedToInternet) },
            removePair: { _, _, _ in },
            validateKey: { _, _ in throw URLError(.notConnectedToInternet) }
        )
        let coldStore = WorkspaceRoomStore(cacheDirectory: cacheDir)
        #expect(coldStore.source == source)
        #expect(coldStore.isReadOnlyCache)
        #expect(!coldStore.canMutate)
        #expect(coldStore.rooms.map(\.name) == ["Cached Cloud Project"])
        #expect(coldStore.allowsRemoteHost(pairID: "pair-a"))
        #expect(!coldStore.allowsRemoteHost(pairID: "pair-other-account"))

        let resolved = await WorkspaceRoomSourceResolver.resolveWithScope(
            serverURL: "https://relay.ctrlx.io",
            credentialProbes: [.init(), .init(pairID: "pair-a", role: "viewer")],
            preferredPrimaryPairID: nil,
            remoteHosts: [],
            localHostID: localHostID,
            previousSource: coldStore.source,
            previousScope: coldStore.hostScope,
            accessClient: offlineAccess
        )
        #expect(resolved.source == source)
        #expect(resolved.hostScope.allowedRemotePairIDs == ["pair-a"])
    }

    @Test("Multi-account pairings isolate allowed remote Hosts and ignore cross-account revision hints (#12)")
    func multiAccountHostIsolation() async {
        let quotaX = RelayQuotaStatus(
            accountID: "acct-X",
            accountName: "X",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let quotaY = RelayQuotaStatus(
            accountID: "acct-Y",
            accountName: "Y",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let client = RelayAccessClient(
            status: { _, pairID, role in
                if pairID == "pair-Y" && role == "viewer" {
                    return RelayAccessStatus(metered: true, quota: quotaY)
                }
                return RelayAccessStatus(metered: true, quota: quotaX)
            },
            removePair: { _, _, _ in },
            validateKey: { _, _ in RelayAccessStatus(metered: true, quota: quotaX) }
        )

        let resolution = await WorkspaceRoomSourceResolver.resolveWithScope(
            serverURL: "https://relay.ctrlx.io",
            credentialProbes: [
                .init(pairID: nil, role: nil),
                .init(pairID: "pair-X", role: "viewer"),
                .init(pairID: "pair-Y", role: "viewer"),
            ],
            preferredPrimaryPairID: nil,
            remoteHosts: [],
            localHostID: UUID(),
            previousSource: .unconfigured,
            previousScope: nil,
            accessClient: client
        )
        #expect(resolution.source.accountID == "acct-X")
        #expect(resolution.hostScope.allowsLocalHost)
        #expect(resolution.hostScope.allowsRemoteHost(pairID: "pair-X"))
        #expect(!resolution.hostScope.allowsRemoteHost(pairID: "pair-Y"))

        // Revision hints arriving from pair-Y must NOT trigger a refresh on acct-X's store
        let listCalls = LockIsolated(0)
        await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in
                    listCalls.withValue { $0 += 1 }
                    return WorkspaceRoomsSnapshot(accountID: "acct-X", revision: 2)
                },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(accountID: "acct-X", revision: 2)) },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(accountID: "acct-X", revision: 2)) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(accountID: "acct-X", revision: 2)) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(accountID: "acct-X", revision: 2)) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(accountID: "acct-X", revision: 2)) }
            )
        } operation: {
            let store = WorkspaceRoomStore()
            store.configureResolution(resolution)
            _ = await store.refresh()
            #expect(listCalls.value == 1)

            store.handleRevisionHint(99, fromPairID: "pair-Y")
            try? await Task.sleep(for: .milliseconds(50))
            #expect(listCalls.value == 1)

            store.handleRevisionHint(99, fromPairID: "pair-X")
            try? await Task.sleep(for: .milliseconds(50))
            #expect(listCalls.value == 2)
        }
    }

    @Test("Stale same-source refresh (rev 10) never overwrites newer mutation response (rev 11) (#13)")
    func staleRefreshDoesNotRegressNewerMutation() async throws {
        let projectID = UUID()
        let hostID = UUID()
        let paneID = UUID()
        let auth = RelayRoomsAuthContext(server: "https://relay.ctrlx.io")
        let source = WorkspaceRoomSource.relayAccount(accountID: "acct-mono", auth: auth)

        let snap10 = WorkspaceRoomsSnapshot(
            accountID: "acct-mono",
            revision: 10,
            rooms: [WorkspaceRoom(id: projectID, name: "Mono", revision: 1, members: [])]
        )
        let snap11 = WorkspaceRoomsSnapshot(
            accountID: "acct-mono",
            revision: 11,
            rooms: [
                WorkspaceRoom(
                    id: projectID,
                    name: "Mono",
                    revision: 2,
                    members: [WorkspaceRoomMember(hostID: hostID, paneID: paneID)]
                ),
            ]
        )

        let refreshStarted = LockIsolated(false)
        let releaseStaleRefresh = AsyncStream<Void>.makeStream()
        defer { releaseStaleRefresh.continuation.finish() }
        let listCount = LockIsolated(0)

        try await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in
                    let n = listCount.withValue { val -> Int in
                        val += 1
                        return val
                    }
                    if n == 1 {
                        return snap10
                    }
                    refreshStarted.setValue(true)
                    for await _ in releaseStaleRefresh.stream {
                        break
                    }
                    return snap10
                },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: snap11) },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: snap11) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: snap11) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: snap11, room: snap11.rooms.first) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: snap11) }
            )
        } operation: {
            let store = WorkspaceRoomStore()
            store.configureSource(source)
            _ = await store.refresh()
            #expect(store.snapshot.revision == 10)

            // Start slow refresh (will resolve with stale rev 10)
            let staleTask = Task { await store.refresh() }
            try await waitUntil { refreshStarted.value }

            // Commit newer mutation (rev 11) while refresh is still in flight
            try await store.assignMember(hostID: hostID, paneID: paneID, to: projectID)
            #expect(store.snapshot.revision == 11)
            #expect(store.room(containing: AgentID(hostID: hostID, paneID: paneID))?.id == projectID)

            // Release stale rev 10 refresh -> store MUST retain rev 11!
            releaseStaleRefresh.continuation.yield()
            releaseStaleRefresh.continuation.finish()
            let returned = await staleTask.value
            #expect(returned?.revision == 11)
            #expect(store.snapshot.revision == 11)
            #expect(store.room(containing: AgentID(hostID: hostID, paneID: paneID))?.id == projectID)
        }
    }

    @Test("Single revision hint arriving mid-flight triggers a bounded follow-up refresh (#13)")
    func revisionHintDuringInFlightRefreshTriggersFollowUp() async throws {
        let projectID = UUID()
        let hostID = UUID()
        let paneID = UUID()
        let auth = RelayRoomsAuthContext(server: "https://relay.ctrlx.io")
        let source = WorkspaceRoomSource.relayAccount(accountID: "acct-hint", auth: auth)

        let snap10 = WorkspaceRoomsSnapshot(
            accountID: "acct-hint",
            revision: 10,
            rooms: [WorkspaceRoom(id: projectID, name: "Hinted", revision: 1, members: [])]
        )
        let snap11 = WorkspaceRoomsSnapshot(
            accountID: "acct-hint",
            revision: 11,
            rooms: [
                WorkspaceRoom(
                    id: projectID,
                    name: "Hinted",
                    revision: 2,
                    members: [WorkspaceRoomMember(hostID: hostID, paneID: paneID)]
                ),
            ]
        )

        let secondRefreshEntered = LockIsolated(false)
        let releaseSecondRefresh = AsyncStream<Void>.makeStream()
        defer { releaseSecondRefresh.continuation.finish() }
        let listCount = LockIsolated(0)

        try await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in
                    let n = listCount.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    if n == 1 {
                        return snap10
                    }
                    if n == 2 {
                        secondRefreshEntered.setValue(true)
                        for await _ in releaseSecondRefresh.stream {
                            break
                        }
                        return snap10
                    }
                    return snap11
                },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: snap11) },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: snap11) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: snap11) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: snap11) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: snap11) }
            )
        } operation: {
            let store = WorkspaceRoomStore()
            store.configureSource(source)
            _ = await store.refresh()
            #expect(store.snapshot.revision == 10)

            // Start an in-flight refresh that already read rev 10
            let slowTask = Task { await store.refresh() }
            try await waitUntil { secondRefreshEntered.value }

            // Another device commits rev 11 and pushes ONE revision hint while rev 10 is in flight
            store.handleRevisionHint(11, fromPairID: nil)

            // Release the old rev 10 read -> store MUST follow up once and reach rev 11!
            releaseSecondRefresh.continuation.yield()
            releaseSecondRefresh.continuation.finish()
            _ = await slowTask.value
            try await waitUntil { await MainActor.run { store.snapshot.revision == 11 } }
            #expect(store.snapshot.revision == 11)
            #expect(store.room(containing: AgentID(hostID: hostID, paneID: paneID))?.id == projectID)
            #expect(listCount.value == 3)
        }
    }

    @Test("Transient remote probe failure stays unprobed for retry while other-account probe stays probed, and stale resolutions are fenced (#12)")
    func transientRemoteProbeRetryAndStaleResolutionFence() async throws {
        let quotaX = RelayQuotaStatus(
            accountID: "acct-X",
            accountName: "X",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let quotaY = RelayQuotaStatus(
            accountID: "acct-Y",
            accountName: "Y",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let failPairB = LockIsolated(true)
        let accessClient = RelayAccessClient(
            status: { _, pairID, role in
                if pairID == "pair-B" && role == "viewer" {
                    if failPairB.value {
                        throw URLError(.timedOut)
                    }
                    return RelayAccessStatus(metered: true, quota: quotaX)
                }
                if pairID == "pair-C" && role == "viewer" {
                    return RelayAccessStatus(metered: true, quota: quotaY)
                }
                return RelayAccessStatus(metered: true, quota: quotaX)
            },
            removePair: { _, _, _ in },
            validateKey: { _, _ in RelayAccessStatus(metered: true, quota: quotaX) }
        )
        let snapX = WorkspaceRoomsSnapshot(accountID: "acct-X", revision: 1)

        try await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in snapX },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: snapX) }
            )
        } operation: {
            let store = WorkspaceRoomStore()
            let probes: [WorkspaceRoomSourceResolver.CredentialProbe] = [
                .init(),
                .init(pairID: "pair-B", role: "viewer"),
                .init(pairID: "pair-C", role: "viewer"),
            ]
            // 1. First pass: pair-B fails transiently, pair-C resolves to another account.
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: probes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: UUID(),
                accessClient: accessClient
            )
            #expect(!store.allowsRemoteHost(pairID: "pair-B"))
            #expect(!store.allowsRemoteHost(pairID: "pair-C"))
            #expect(store.needsRemoteScopeProbe(pairID: "pair-B"))
            #expect(!store.needsRemoteScopeProbe(pairID: "pair-C"))

            // 2. Transient error clears -> retry admits pair-B and marks it probed.
            failPairB.setValue(false)
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: probes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: UUID(),
                accessClient: accessClient
            )
            #expect(store.allowsRemoteHost(pairID: "pair-B"))
            #expect(!store.needsRemoteScopeProbe(pairID: "pair-B"))
            #expect(!store.allowsRemoteHost(pairID: "pair-C"))

            // 3. Out-of-order concurrent resolution: slow Call 1 (without pair-B) finishes after Call 2 (with pair-B) -> fenced!
            let call1Started = LockIsolated(false)
            let releaseCall1 = AsyncStream<Void>.makeStream()
            defer { releaseCall1.continuation.finish() }
            let slowClient = RelayAccessClient(
                status: { _, _, _ in
                    call1Started.setValue(true)
                    for await _ in releaseCall1.stream {
                        break
                    }
                    return RelayAccessStatus(metered: true, quota: quotaX)
                },
                removePair: { _, _, _ in },
                validateKey: { _, _ in RelayAccessStatus(metered: true, quota: quotaX) }
            )
            let call1 = Task {
                await store.resolveAndConfigure(
                    serverURL: "https://relay.ctrlx.io",
                    credentialProbes: [.init()],
                    preferredPrimaryPairID: nil,
                    remoteHosts: [],
                    localHostID: UUID(),
                    accessClient: slowClient
                )
            }
            try await waitUntil { call1Started.value }

            // Newer Call 2 includes pair-B and completes immediately.
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: [.init(), .init(pairID: "pair-B", role: "viewer")],
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: UUID(),
                accessClient: accessClient
            )
            #expect(store.allowsRemoteHost(pairID: "pair-B"))

            // Release stale Call 1 -> must NOT drop pair-B!
            releaseCall1.continuation.yield()
            releaseCall1.continuation.finish()
            _ = await call1.value
            #expect(store.allowsRemoteHost(pairID: "pair-B"))
            #expect(store.probedRemotePairIDs.contains("pair-B"))
        }
    }

    @Test("Partial account probe timeout preserves active account in offline cache without silently switching to another paired account (#12)")
    func partialAccountProbeTimeoutPreservesActiveAccountWithoutSilentSwitch() async {
        let quotaX = RelayQuotaStatus(
            accountID: "acct-X",
            accountName: "X",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let quotaY = RelayQuotaStatus(
            accountID: "acct-Y",
            accountName: "Y",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let snapX = WorkspaceRoomsSnapshot(
            accountID: "acct-X",
            revision: 3,
            rooms: [WorkspaceRoom(name: "X Project")]
        )
        let snapY = WorkspaceRoomsSnapshot(
            accountID: "acct-Y",
            revision: 1,
            rooms: [WorkspaceRoom(name: "Y Project")]
        )

        enum AccountXProbeMode: Sendable {
            case online
            case transientTimeout
            case loggedOut
        }
        let xMode = LockIsolated(AccountXProbeMode.online)
        let pairZTimeout = LockIsolated(false)
        let accessClient = RelayAccessClient(
            status: { _, pairID, role in
                if pairID == "pair-Y" && role == "viewer" {
                    return RelayAccessStatus(metered: true, quota: quotaY)
                }
                if pairID == "pair-Z" && role == "viewer" {
                    if pairZTimeout.value {
                        throw URLError(.timedOut)
                    }
                    return RelayAccessStatus(metered: true, quota: quotaY)
                }
                switch xMode.value {
                case .online:
                    return RelayAccessStatus(metered: true, quota: quotaX)
                case .transientTimeout:
                    throw URLError(.timedOut)
                case .loggedOut:
                    return RelayAccessStatus(
                        metered: true,
                        quota: nil,
                        failure: RelayAccessFailure(code: .authenticationRequired, message: "Signed out")
                    )
                }
            },
            removePair: { _, _, _ in },
            validateKey: { _, _ in RelayAccessStatus(metered: true, quota: quotaX) }
        )

        let probes: [WorkspaceRoomSourceResolver.CredentialProbe] = [
            .init(),
            .init(pairID: "pair-X", role: "viewer"),
            .init(pairID: "pair-Y", role: "viewer"),
            .init(pairID: "pair-Z", role: "viewer"),
        ]

        await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { auth in
                    if auth.pairID == "pair-Y" {
                        return snapY
                    }
                    if xMode.value == .transientTimeout {
                        throw WorkspaceRoomError(code: .offline, message: "Timed out")
                    }
                    return snapX
                },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: snapX) }
            )
        } operation: {
            let store = WorkspaceRoomStore()

            // 1. Start online on acct-X with pair-X allowed and pair-Y isolated.
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: probes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: UUID(),
                accessClient: accessClient
            )
            #expect(store.source.accountID == "acct-X")
            #expect(store.isAuthoritativeOnline)
            #expect(store.rooms.map(\.name) == ["X Project"])
            #expect(store.allowsRemoteHost(pairID: "pair-X"))
            #expect(!store.allowsRemoteHost(pairID: "pair-Y"))

            // 2. All acct-X probes time out while pair-Y succeeds -> MUST preserve acct-X read-only cache!
            xMode.setValue(.transientTimeout)
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: probes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: UUID(),
                accessClient: accessClient
            )
            #expect(store.source.accountID == "acct-X")
            #expect(store.isReadOnlyCache)
            #expect(store.rooms.map(\.name) == ["X Project"])
            #expect(store.allowsRemoteHost(pairID: "pair-X"))
            #expect(!store.allowsRemoteHost(pairID: "pair-Y"))
            #expect(store.needsRemoteScopeProbe(pairID: "pair-X"))
            #expect(!store.needsRemoteScopeProbe(pairID: "pair-Y"))

            // 3. acct-X recovers -> stays on acct-X and returns online!
            xMode.setValue(.online)
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: probes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: UUID(),
                accessClient: accessClient
            )
            #expect(store.source.accountID == "acct-X")
            #expect(store.isAuthoritativeOnline)
            #expect(store.allowsRemoteHost(pairID: "pair-X"))
            #expect(!store.allowsRemoteHost(pairID: "pair-Y"))

            // 4. Definitive sign-out on acct-X MUST switch to acct-Y even when an unrelated
            // pair-Z probe times out concurrently (#12).
            xMode.setValue(.loggedOut)
            pairZTimeout.setValue(true)
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: probes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: UUID(),
                accessClient: accessClient
            )
            #expect(store.source.accountID == "acct-Y")
            #expect(store.rooms.map(\.name) == ["Y Project"])
            #expect(store.allowsRemoteHost(pairID: "pair-Y"))
            #expect(!store.allowsRemoteHost(pairID: "pair-X"))
        }
    }

    @Test("Single-account definitive auth failure clears signed-out cache and persisted source while offline timeout preserves read-only cache (#12)")
    func definitiveAuthFailureOnAllCredentialsClearsSignedOutCacheWhileOfflineTimeoutPreservesCache() async {
        let cacheDir = tempCacheDir()
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let quotaX = RelayQuotaStatus(
            accountID: "acct-X",
            accountName: "X",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let snapX = WorkspaceRoomsSnapshot(
            accountID: "acct-X",
            revision: 2,
            rooms: [WorkspaceRoom(name: "X Project")]
        )

        enum Mode: Sendable {
            case online
            case offlineTimeout
            case loggedOut
        }
        let mode = LockIsolated(Mode.online)
        let listUnauthorized = LockIsolated(false)
        let pairZTimeout = LockIsolated(false)

        let accessClient = RelayAccessClient(
            status: { _, pairID, role in
                if pairID == "pair-Z" && role == "viewer", pairZTimeout.value {
                    throw URLError(.timedOut)
                }
                switch mode.value {
                case .online:
                    return RelayAccessStatus(metered: true, quota: quotaX)
                case .offlineTimeout:
                    throw URLError(.timedOut)
                case .loggedOut:
                    return RelayAccessStatus(
                        metered: true,
                        quota: nil,
                        failure: RelayAccessFailure(code: .authenticationRequired, message: "Signed out")
                    )
                }
            },
            removePair: { _, _, _ in },
            validateKey: { _, _ in RelayAccessStatus(metered: true, quota: quotaX) }
        )

        let localHostID = UUID()
        let baseProbes: [WorkspaceRoomSourceResolver.CredentialProbe] = [
            .init(),
            .init(pairID: "pair-X", role: "viewer"),
        ]

        await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in
                    if listUnauthorized.value {
                        throw WorkspaceRoomError(code: .unauthorized, message: "401 Unauthorized")
                    }
                    if mode.value == .offlineTimeout {
                        throw WorkspaceRoomError(code: .offline, message: "Offline")
                    }
                    if mode.value == .loggedOut {
                        throw WorkspaceRoomError(code: .unauthorized, message: "Signed out")
                    }
                    return snapX
                },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: snapX) }
            )
        } operation: {
            let store = WorkspaceRoomStore(cacheDirectory: cacheDir)

            // 1. Online sign-in on single metered account X populates snapshot and persisted source.
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: baseProbes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: localHostID,
                accessClient: accessClient
            )
            #expect(store.source.accountID == "acct-X")
            #expect(store.isAuthoritativeOnline)
            #expect(store.rooms.map(\.name) == ["X Project"])

            let warmRestore = WorkspaceRoomStore(cacheDirectory: cacheDir)
            #expect(warmRestore.source.accountID == "acct-X")
            #expect(warmRestore.rooms.map(\.name) == ["X Project"])

            // 2. Preserved path: transient network timeout on all probes preserves read-only offline cache.
            mode.setValue(.offlineTimeout)
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: baseProbes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: localHostID,
                accessClient: accessClient
            )
            #expect(store.source.accountID == "acct-X")
            #expect(store.isReadOnlyCache)
            #expect(store.rooms.map(\.name) == ["X Project"])

            // 3. Direct refresh hitting 401/403 on `.relayAccount` transitions to `.unconfigured`,
            // clears visible snapshot and persisted source, and never leaves `isLoading` stranded.
            listUnauthorized.setValue(true)
            _ = await store.refresh(forceFresh: true)
            #expect(store.source == .unconfigured)
            #expect(store.rooms.isEmpty)
            #expect(!store.isAuthoritativeOnline)
            #expect(!store.isLoading)
            let afterDirectUnauthorized = WorkspaceRoomStore(cacheDirectory: cacheDir)
            #expect(afterDirectUnauthorized.source == .unconfigured)
            #expect(afterDirectUnauthorized.rooms.isEmpty)

            // 4. Re-authenticate online on the SAME account & host scope -> MUST re-persist `last-source.json`
            // so a subsequent offline cold restart restores read-only X instead of losing source / falling back to `.localHost` (#12).
            listUnauthorized.setValue(false)
            mode.setValue(.online)
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: baseProbes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: localHostID,
                accessClient: accessClient
            )
            #expect(store.source.accountID == "acct-X")
            #expect(store.rooms.map(\.name) == ["X Project"])

            let reauthedColdRestart = WorkspaceRoomStore(cacheDirectory: cacheDir)
            #expect(reauthedColdRestart.source.accountID == "acct-X")
            #expect(reauthedColdRestart.isReadOnlyCache)
            #expect(reauthedColdRestart.rooms.map(\.name) == ["X Project"])

            // Offline probe after re-auth cold restart stays on read-only acct-X (never falls back to `.localHost`).
            mode.setValue(.offlineTimeout)
            _ = await reauthedColdRestart.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: baseProbes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: localHostID,
                accessClient: accessClient
            )
            #expect(reauthedColdRestart.source.accountID == "acct-X")
            #expect(reauthedColdRestart.isReadOnlyCache)
            #expect(reauthedColdRestart.rooms.map(\.name) == ["X Project"])

            // 5. Definitively sign out ALL credentials (no second valid account Y, even with an
            // unrelated pair-Z probe timing out concurrently and a localHostID present).
            mode.setValue(.loggedOut)
            pairZTimeout.setValue(true)
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: baseProbes + [.init(pairID: "pair-Z", role: "viewer")],
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: localHostID,
                accessClient: accessClient
            )
            #expect(store.source == .unconfigured)
            #expect(store.hostScope == .empty)
            #expect(store.rooms.isEmpty)
            #expect(!store.isAuthoritativeOnline)

            // Cold restart MUST NOT resurrect signed-out account X or cached Projects.
            let coldRestart = WorkspaceRoomStore(cacheDirectory: cacheDir)
            #expect(coldRestart.source == .unconfigured)
            #expect(coldRestart.rooms.isEmpty)
        }
    }

    @Test("Unauthorized mutations clear cache/source, and in-flight refresh/verify/mutate/resolve cannot resurrect 401-cleared account (#12)")
    func unauthorizedMutationsAndInterleavedInFlightResponsesCannotResurrectSignedOutAccount() async throws {
        let cacheDir = tempCacheDir()
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let localHostID = UUID()
        let paneA = UUID()
        let projectID = UUID()
        let memberA = WorkspaceRoomMember(hostID: localHostID, paneID: paneA)
        let projectX = WorkspaceRoom(id: projectID, name: "X Project", revision: 1, members: [memberA])
        let snapX = WorkspaceRoomsSnapshot(accountID: "acct-X", revision: 2, rooms: [projectX])
        let quotaX = RelayQuotaStatus(
            accountID: "acct-X",
            accountName: "X",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )

        let suspendNextList = LockIsolated(false)
        let listSuspended = LockIsolated(false)
        let releaseList = AsyncStream<Void>.makeStream()
        let failListUnauthorized = LockIsolated(false)

        let failUpdateUnauthorized = LockIsolated(false)
        let suspendNextUpdate = LockIsolated(false)
        let updateSuspended = LockIsolated(false)
        let releaseUpdate = AsyncStream<Void>.makeStream()

        let failAssignUnauthorized = LockIsolated(false)

        let suspendNextStatus = LockIsolated(false)
        let statusSuspended = LockIsolated(false)
        let releaseStatus = AsyncStream<Void>.makeStream()

        defer {
            releaseList.continuation.finish()
            releaseUpdate.continuation.finish()
            releaseStatus.continuation.finish()
        }

        let accessClient = RelayAccessClient(
            status: { _, _, _ in
                let shouldSuspend = suspendNextStatus.withValue { flag -> Bool in
                    if flag {
                        flag = false
                        return true
                    }
                    return false
                }
                if shouldSuspend {
                    statusSuspended.setValue(true)
                    for await _ in releaseStatus.stream {
                        break
                    }
                }
                return RelayAccessStatus(metered: true, quota: quotaX)
            },
            removePair: { _, _, _ in },
            validateKey: { _, _ in RelayAccessStatus(metered: true, quota: quotaX) }
        )

        let probes: [WorkspaceRoomSourceResolver.CredentialProbe] = [
            .init(),
            .init(pairID: "pair-X", role: "viewer"),
        ]

        try await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in
                    let shouldSuspend = suspendNextList.withValue { flag -> Bool in
                        if flag {
                            flag = false
                            return true
                        }
                        return false
                    }
                    if shouldSuspend {
                        listSuspended.setValue(true)
                        for await _ in releaseList.stream {
                            break
                        }
                        return snapX
                    }
                    if failListUnauthorized.value {
                        throw WorkspaceRoomError(code: .unauthorized, message: "401 Unauthorized")
                    }
                    return snapX
                },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: snapX, room: projectX) },
                update: { _, _, _ in
                    let shouldSuspend = suspendNextUpdate.withValue { flag -> Bool in
                        if flag {
                            flag = false
                            return true
                        }
                        return false
                    }
                    if shouldSuspend {
                        updateSuspended.setValue(true)
                        for await _ in releaseUpdate.stream {
                            break
                        }
                        return WorkspaceRoomsResponse(snapshot: snapX, room: projectX)
                    }
                    if failUpdateUnauthorized.value {
                        throw WorkspaceRoomError(code: .unauthorized, message: "401 Unauthorized")
                    }
                    return WorkspaceRoomsResponse(snapshot: snapX, room: projectX)
                },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                assignMember: { _, _ in
                    if failAssignUnauthorized.value {
                        throw WorkspaceRoomError(code: .unauthorized, message: "401 Unauthorized")
                    }
                    return WorkspaceRoomsResponse(snapshot: snapX, room: projectX)
                },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: snapX) }
            )
        } operation: {
            let store = WorkspaceRoomStore(cacheDirectory: cacheDir)

            // 1. Online sign-in, then `updateProject` receives 401 -> clears snapshot, `.unconfigured`, no cold-start restore.
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: probes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: localHostID,
                accessClient: accessClient
            )
            #expect(store.rooms.map(\.name) == ["X Project"])
            #expect(store.canMutate)

            failUpdateUnauthorized.setValue(true)
            await #expect(throws: WorkspaceRoomError.self) {
                _ = try await store.updateRoom(id: projectID, name: "Renamed", expectedRevision: 1)
            }
            #expect(store.source == .unconfigured)
            #expect(store.rooms.isEmpty)
            #expect(!store.canMutate)
            let afterUpdate401 = WorkspaceRoomStore(cacheDirectory: cacheDir)
            #expect(afterUpdate401.source == .unconfigured)
            #expect(afterUpdate401.rooms.isEmpty)

            // 2. Re-auth on same account X -> persists source again; then `assignMember` receives 401 -> clears again.
            failUpdateUnauthorized.setValue(false)
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: probes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: localHostID,
                accessClient: accessClient
            )
            #expect(store.rooms.map(\.name) == ["X Project"])
            let afterReauth = WorkspaceRoomStore(cacheDirectory: cacheDir)
            #expect(afterReauth.source.accountID == "acct-X")
            #expect(afterReauth.rooms.map(\.name) == ["X Project"])

            failAssignUnauthorized.setValue(true)
            await #expect(throws: WorkspaceRoomError.self) {
                try await store.assignMember(hostID: localHostID, paneID: paneA, to: nil)
            }
            #expect(store.source == .unconfigured)
            #expect(store.rooms.isEmpty)
            #expect(!store.canMutate)
            let afterAssign401 = WorkspaceRoomStore(cacheDirectory: cacheDir)
            #expect(afterAssign401.source == .unconfigured)
            #expect(afterAssign401.rooms.isEmpty)

            // 3. Interleave suspended in-flight `verifyFreshMembership` (refresh #1), suspended `updateProject` (mutate #1),
            // and suspended `resolveAndConfigure` WITH a concurrent forced `refresh` returning 401 -> none may resurrect X!
            failAssignUnauthorized.setValue(false)
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: probes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: localHostID,
                accessClient: accessClient
            )
            #expect(store.rooms.map(\.name) == ["X Project"])

            suspendNextList.setValue(true)
            let staleVerifyTask = Task {
                try await store.verifyFreshMembership(roomID: projectID, requiredAgents: [memberA.agentID])
            }
            try await waitUntil { listSuspended.value }

            suspendNextUpdate.setValue(true)
            let staleMutateTask = Task {
                try await store.updateRoom(id: projectID, name: "Stale Write", expectedRevision: 1)
            }
            try await waitUntil { updateSuspended.value }

            suspendNextStatus.setValue(true)
            let staleResolveTask = Task {
                await store.resolveAndConfigure(
                    serverURL: "https://relay.ctrlx.io",
                    credentialProbes: probes,
                    preferredPrimaryPairID: nil,
                    remoteHosts: [],
                    localHostID: localHostID,
                    accessClient: accessClient
                )
            }
            try await waitUntil { statusSuspended.value }

            // Now a forced refresh hits explicit 401 -> clears account and bumps `sourceGeneration` + `resolutionGeneration`!
            failListUnauthorized.setValue(true)
            let unauthorizedRefresh = await store.refresh(forceFresh: true)
            #expect(unauthorizedRefresh == nil)
            #expect(store.source == .unconfigured)
            #expect(store.rooms.isEmpty)
            #expect(!store.canMutate)
            #expect(!store.isLoading)

            // Release all three pre-401 in-flight operations -> every single one MUST be fenced and leave store cleared!
            releaseList.continuation.yield()
            releaseList.continuation.finish()
            releaseUpdate.continuation.yield()
            releaseUpdate.continuation.finish()
            releaseStatus.continuation.yield()
            releaseStatus.continuation.finish()

            await #expect(throws: WorkspaceRoomError.self) {
                _ = try await staleVerifyTask.value
            }
            await #expect(throws: WorkspaceRoomError.self) {
                _ = try await staleMutateTask.value
            }
            let staleResolveResult = await staleResolveTask.value
            #expect(staleResolveResult == nil)

            #expect(store.source == .unconfigured)
            #expect(store.rooms.isEmpty)
            #expect(!store.canMutate)
            #expect(!store.isAuthoritativeOnline)
            #expect(!store.isLoading)
            let finalColdRestart = WorkspaceRoomStore(cacheDirectory: cacheDir)
            #expect(finalColdRestart.source == .unconfigured)
            #expect(finalColdRestart.rooms.isEmpty)
        }
    }

    @Test("Standalone Mac recovers after 401 via Settings key save and Refresh, and account switch blocks cross-account writes (#12-3/#12-1)")
    func standaloneMacRecoversAfter401ViaSettingsAndRefreshAndBlocksCrossAccountWrites() async throws {
        let cacheDir = tempCacheDir()
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let localHostID = UUID()
        let serverURL = "https://relay.ctrlx.io"
        let quotaX = RelayQuotaStatus(
            accountID: "acct-X",
            accountName: "X",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let quotaY = RelayQuotaStatus(
            accountID: "acct-Y",
            accountName: "Y",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let snapX = WorkspaceRoomsSnapshot(
            accountID: "acct-X",
            revision: 2,
            rooms: [WorkspaceRoom(name: "X Project")]
        )
        let snapY = WorkspaceRoomsSnapshot(
            accountID: "acct-Y",
            revision: 1,
            rooms: [WorkspaceRoom(name: "Y Project")]
        )

        let storedKey = LockIsolated<String?>("key-X")
        let revokedKeys = LockIsolated<Set<String>>([])
        let createdByAccount = LockIsolated<[String: [String]]>([:])
        let lastObservedExpectedHeader = LockIsolated<String?>(nil)
        let statusTimeoutOnLocalProbe = LockIsolated(false)
        let listOffline = LockIsolated(false)
        let failNextCredentialSave = LockIsolated(false)
        let includePairedAccountZ = LockIsolated(false)

        let quotaZ = RelayQuotaStatus(
            accountID: "acct-Z",
            accountName: "Z",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )

        let suspendNextCredentialSave = LockIsolated(false)
        let credentialSaveEntered = LockIsolated(false)
        let releaseCredentialSave = AsyncStream<Void>.makeStream()
        defer { releaseCredentialSave.continuation.finish() }

        let accountForKey: @Sendable (String?) -> String? = { key in
            switch key {
            case "key-X": "acct-X"
            case "key-Y": "acct-Y"
            default: nil
            }
        }

        let credentials = RelayCredentials(
            load: { _, _, _ in storedKey.value },
            save: { token, _, _, _ in
                let shouldFail = failNextCredentialSave.withValue { flag -> Bool in
                    if flag {
                        flag = false
                        return true
                    }
                    return false
                }
                if shouldFail {
                    throw URLError(.cannotWriteToFile)
                }
                let shouldSuspend = suspendNextCredentialSave.withValue { flag -> Bool in
                    if flag {
                        flag = false
                        return true
                    }
                    return false
                }
                if shouldSuspend {
                    credentialSaveEntered.setValue(true)
                    for await _ in releaseCredentialSave.stream {
                        break
                    }
                }
                storedKey.setValue(token)
            },
            delete: { _, _, _ in storedKey.setValue(nil) }
        )

        let accessClient = RelayAccessClient(
            status: { _, pairID, role in
                if pairID == "pair-Z" && role == "viewer" {
                    return RelayAccessStatus(metered: true, quota: quotaZ)
                }
                if statusTimeoutOnLocalProbe.value {
                    throw URLError(.timedOut)
                }
                guard let key = storedKey.value, !revokedKeys.value.contains(key), let acct = accountForKey(key) else {
                    return RelayAccessStatus(
                        metered: true,
                        quota: nil,
                        failure: RelayAccessFailure(code: .authenticationRequired, message: "Signed out")
                    )
                }
                return RelayAccessStatus(metered: true, quota: acct == "acct-X" ? quotaX : quotaY)
            },
            removePair: { _, _, _ in },
            validateKey: { _, key in
                guard !revokedKeys.value.contains(key), let acct = accountForKey(key) else {
                    throw RelayAccessFailure(code: .authenticationRequired, message: "Invalid key")
                }
                return RelayAccessStatus(metered: true, quota: acct == "acct-X" ? quotaX : quotaY)
            }
        )

        try await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { auth in
                    lastObservedExpectedHeader.setValue(auth.expectedAccountID)
                    if listOffline.value {
                        throw WorkspaceRoomError(code: .offline, message: "Offline")
                    }
                    guard let key = storedKey.value, !revokedKeys.value.contains(key), let acct = accountForKey(key) else {
                        throw WorkspaceRoomError(code: .unauthorized, message: "401 Unauthorized")
                    }
                    if let expected = auth.expectedAccountID, expected != acct {
                        throw WorkspaceRoomError(code: .unauthorized, message: "Relay credential belongs to a different account.")
                    }
                    return acct == "acct-X" ? snapX : snapY
                },
                create: { request, auth in
                    lastObservedExpectedHeader.setValue(auth.expectedAccountID)
                    guard let key = storedKey.value, !revokedKeys.value.contains(key), let acct = accountForKey(key) else {
                        throw WorkspaceRoomError(code: .unauthorized, message: "401 Unauthorized")
                    }
                    if let expected = auth.expectedAccountID, expected != acct {
                        throw WorkspaceRoomError(code: .unauthorized, message: "Relay credential belongs to a different account.")
                    }
                    createdByAccount.withValue { $0[acct, default: []].append(request.name) }
                    let created = WorkspaceRoom(name: request.name)
                    let base = acct == "acct-X" ? snapX : snapY
                    let updated = WorkspaceRoomsSnapshot(accountID: acct, revision: base.revision + 1, rooms: base.rooms + [created])
                    return WorkspaceRoomsResponse(snapshot: updated, room: created)
                },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: snapX) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: snapX) }
            )
        } operation: {
            let liveLocalTransport = WorkspaceRoomHostTransport { _ in
                WorkspaceRoomsResponse(hostID: localHostID, snapshot: WorkspaceRoomsSnapshot())
            }
            let store = WorkspaceRoomStore(cacheDirectory: cacheDir, localHostTransport: liveLocalTransport)
            let resolveStandaloneMac: @MainActor @Sendable () async -> Void = { [weak store] in
                guard let store else { return }
                var probes: [WorkspaceRoomSourceResolver.CredentialProbe] = [.init()]
                if includePairedAccountZ.value {
                    probes.append(.init(pairID: "pair-Z", role: "viewer"))
                }
                _ = await store.resolveAndConfigure(
                    serverURL: serverURL,
                    credentialProbes: probes,
                    preferredPrimaryPairID: nil,
                    remoteHosts: [],
                    localHostID: localHostID,
                    accessClient: accessClient
                )
            }
            store.configureSourceResolver(resolveStandaloneMac)

            // 1. Standalone Mac (0 paired remote Hosts) signs into acct-X.
            await resolveStandaloneMac()
            #expect(store.source.accountID == "acct-X")
            #expect(store.rooms.map(\.name) == ["X Project"])
            #expect(store.canMutate)
            #expect(lastObservedExpectedHeader.value == "acct-X")

            // 2. Credential expires -> 401 moves store to `.unconfigured`.
            revokedKeys.setValue(["key-X"])
            _ = await store.refresh(forceFresh: true)
            #expect(store.source == .unconfigured)
            #expect(store.rooms.isEmpty)
            #expect(!store.canMutate)

            // 3. Once key-X is re-activated, clicking sidebar Refresh (`store.refresh()`) while `.unconfigured`
            // re-resolves via `sourceResolver` WITHOUT needing restart or paired remote Hosts (#12-3).
            revokedKeys.setValue([])
            let recoveredByRefresh = await store.refresh()
            #expect(recoveredByRefresh?.rooms.map(\.name) == ["X Project"])
            #expect(store.source.accountID == "acct-X")
            #expect(store.canMutate)

            // 4. Trigger 401 again, then re-save key-X via the exact Settings save path -> recovers immediately
            // AND re-persists `last-source.json` for offline cold restart (#12-3).
            revokedKeys.setValue(["key-X"])
            _ = await store.refresh(forceFresh: true)
            #expect(store.source == .unconfigured)

            revokedKeys.setValue([])
            let savedStatus = try await RelayAccessSettingsSection.persistValidatedAccountKey(
                "key-X",
                server: serverURL,
                client: accessClient,
                credentials: credentials,
                onWillChange: { store.beginRelayCredentialChange() },
                onDidChange: { accountID, savedServer in
                    store.finishRelayCredentialChange(validatedAccountID: accountID, serverURL: savedServer)
                    await resolveStandaloneMac()
                }
            )
            #expect(savedStatus?.quota?.accountID == "acct-X")
            #expect(store.source.accountID == "acct-X")
            #expect(store.rooms.map(\.name) == ["X Project"])
            #expect(store.canMutate)
            let coldAfterSettingsSave = WorkspaceRoomStore(cacheDirectory: cacheDir)
            #expect(coldAfterSettingsSave.source.accountID == "acct-X")
            #expect(coldAfterSettingsSave.rooms.map(\.name) == ["X Project"])

            // 4b. Post-save `status` timeout with live `localHostTransport` AND another paired account Z
            // MUST preserve validated acct-X in read-only cache — NEVER fall back to writable `.localHost`
            // and NEVER switch to acct-Z (#12-3).
            statusTimeoutOnLocalProbe.setValue(true)
            listOffline.setValue(true)
            includePairedAccountZ.setValue(true)
            _ = try await RelayAccessSettingsSection.persistValidatedAccountKey(
                "key-X",
                server: serverURL,
                client: accessClient,
                credentials: credentials,
                onWillChange: { store.beginRelayCredentialChange() },
                onDidChange: { accountID, savedServer in
                    store.finishRelayCredentialChange(validatedAccountID: accountID, serverURL: savedServer)
                    await resolveStandaloneMac()
                }
            )
            #expect(store.source.accountID == "acct-X")
            #expect(store.isReadOnlyCache)
            #expect(!store.canMutate)
            #expect(store.rooms.map(\.name) == ["X Project"])

            // 4c. Keychain save failure during transient outage also restores prior acct-X read-only and unlocks refresh.
            failNextCredentialSave.setValue(true)
            await #expect(throws: URLError.self) {
                _ = try await RelayAccessSettingsSection.persistValidatedAccountKey(
                    "key-X",
                    server: serverURL,
                    client: accessClient,
                    credentials: credentials,
                    onWillChange: { store.beginRelayCredentialChange() },
                    onDidChange: { accountID, savedServer in
                        store.finishRelayCredentialChange(validatedAccountID: accountID, serverURL: savedServer)
                        await resolveStandaloneMac()
                    }
                )
            }
            #expect(store.source.accountID == "acct-X")
            #expect(store.isReadOnlyCache)
            #expect(!store.canMutate)

            // Recover online before testing X -> Y switch.
            statusTimeoutOnLocalProbe.setValue(false)
            listOffline.setValue(false)
            includePairedAccountZ.setValue(false)
            await resolveStandaloneMac()
            #expect(store.source.accountID == "acct-X")
            #expect(store.canMutate)

            // 5. Switch from acct-X to acct-Y via Settings: while `credentials.save` is suspended,
            // concurrent `store.refresh()` AND direct `store.resolveAndConfigure(...)` are BOTH blocked
            // from re-opening old acct-X writes (#12-1).
            suspendNextCredentialSave.setValue(true)
            let switchTask = Task {
                try await RelayAccessSettingsSection.persistValidatedAccountKey(
                    "key-Y",
                    server: serverURL,
                    client: accessClient,
                    credentials: credentials,
                    onWillChange: { store.beginRelayCredentialChange() },
                    onDidChange: { accountID, savedServer in
                        store.finishRelayCredentialChange(validatedAccountID: accountID, serverURL: savedServer)
                        await resolveStandaloneMac()
                    }
                )
            }
            try await waitUntil { credentialSaveEntered.value }
            let midSwitchRefresh = await store.refresh()
            #expect(midSwitchRefresh == nil)
            let midSwitchResolve = await store.resolveAndConfigure(
                serverURL: serverURL,
                credentialProbes: [.init()],
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: localHostID,
                accessClient: accessClient
            )
            #expect(midSwitchResolve == nil)
            #expect(store.source == .unconfigured)
            #expect(!store.canMutate)
            await #expect(throws: WorkspaceRoomError.self) {
                _ = try await store.createRoom(name: "Mid-Switch Blocked")
            }
            #expect(createdByAccount.value.isEmpty)

            releaseCredentialSave.continuation.yield()
            releaseCredentialSave.continuation.finish()
            _ = try await switchTask.value
            #expect(store.source.accountID == "acct-Y")
            #expect(store.rooms.map(\.name) == ["Y Project"])
            #expect(store.canMutate)

            // 6. Even if Keychain is swapped out-of-band (key-Y -> key-X) without UI re-resolution,
            // `createProject` sends `expectedAccountID: "acct-Y"`, rejects BEFORE writing into acct-X,
            // and clears stale acct-Y (#12-1).
            storedKey.setValue("key-X")
            await #expect(throws: WorkspaceRoomError.self) {
                _ = try await store.createRoom(name: "Wrong Account Project")
            }
            #expect(lastObservedExpectedHeader.value == "acct-Y")
            #expect(createdByAccount.value["acct-X"] == nil)
            #expect(createdByAccount.value["acct-Y"] == nil)
            #expect(store.source == .unconfigured)
            #expect(store.rooms.isEmpty)
            #expect(!store.canMutate)

            // 7. Preserved path: self-hosted `.localHost` source is untouched by credential change hooks.
            let localStore = WorkspaceRoomStore(localHostTransport: liveLocalTransport)
            localStore.configureSource(.localHost(hostID: localHostID))
            localStore.beginRelayCredentialChange()
            localStore.finishRelayCredentialChange(validatedAccountID: nil, serverURL: "")
            #expect(localStore.source == .localHost(hostID: localHostID))
            #expect(localStore.canMutate)
        }
    }

    @Test("Weak-capturing sourceResolver closure allows WorkspaceRoomStore to deallocate cleanly (#12-3)")
    func sourceResolverWithWeakCaptureDeallocatesStore() {
        weak var weakStore: WorkspaceRoomStore?
        do {
            let store = WorkspaceRoomStore()
            weakStore = store
            store.configureSourceResolver { [weak store] in
                _ = store?.source
            }
        }
        #expect(weakStore == nil)
    }

    @Test("RemoteRoomBindPoller reports disconnect after create, resolves delayed identity, and times out cleanly (#16)")
    func remoteProjectBindPollerDisconnectAndDelayedIdentity() async {
        let hostID = UUID()
        let paneID = UUID()

        // 1. Disconnects before identity arrives -> `.disconnected` (never silent return!)
        var connected = true
        var refreshes = 0
        let disconnected = await RemoteRoomBindPoller.poll(
            attempts: 5,
            delay: .zero,
            isConnected: { connected },
            lookup: { nil },
            requestRefresh: {
                refreshes += 1
                connected = false
            }
        )
        #expect(disconnected == .disconnected)
        #expect(refreshes == 1)

        // 2. Identity arrives on frame 2 -> `.ready`
        var frame = 0
        let ready = await RemoteRoomBindPoller.poll(
            attempts: 3,
            delay: .zero,
            isConnected: { true },
            lookup: { frame >= 1 ? (hostID: hostID, paneID: paneID, displayName: "agent-b") : nil },
            requestRefresh: { frame += 1 }
        )
        #expect(ready == .ready(hostID: hostID, paneID: paneID, displayName: "agent-b"))

        // 3. Stays connected with no identity -> `.timedOut`
        let timedOut = await RemoteRoomBindPoller.poll(
            attempts: 2,
            delay: .zero,
            isConnected: { true },
            lookup: { nil },
            requestRefresh: { }
        )
        #expect(timedOut == .timedOut)
    }

    @Test("Remote create/fork Project binding rejects stale tmux server incarnation reusing %1 until matching identity arrives (#16)")
    func remoteBindRejectsStaleServerIncarnationReusingPaneID() async {
        let hostID = UUID()
        let pairID = "pair-ios-1"
        let sessionB = UUID()
        let sessionA = UUID()
        let stalePaneUUID = UUID()
        let freshPaneUUID = UUID()
        let sourcePaneUUID = UUID()

        let scopeB = WorkspaceIdentityScope(hostID: hostID, serverID: "server-B")
        let scopeA = WorkspaceIdentityScope(hostID: hostID, serverID: "server-A")
        let staleIdentity = WorkspacePaneIdentity(serverID: "server-B", sessionID: sessionB, windowID: UUID(), paneID: stalePaneUUID)
        let freshIdentity = WorkspacePaneIdentity(serverID: "server-A", sessionID: sessionA, windowID: UUID(), paneID: freshPaneUUID)
        let sourceIdentity = WorkspacePaneIdentity(serverID: "server-A", sessionID: sessionA, windowID: UUID(), paneID: sourcePaneUUID)

        let stalePane = PaneState(
            paneId: "%1",
            sessionName: "room",
            tmuxWindowId: "@1",
            windowName: "old",
            workspaceIdentity: staleIdentity
        )
        let freshPane = PaneState(
            paneId: "%1",
            sessionName: "room",
            tmuxWindowId: "@1",
            windowName: "created",
            workspaceIdentity: freshIdentity
        )
        let sourcePane = PaneState(
            paneId: "%1",
            sessionName: "room",
            tmuxWindowId: "@1",
            windowName: "source",
            workspaceIdentity: sourceIdentity
        )

        var inputState = ViewerWorkspaceInputState()
        inputState.update(
            .init(
                pairId: pairID,
                paneStates: ["%1": stalePane],
                workspaceIdentity: scopeB,
                supportsWorkspaceInputIdentity: true
            )
        )

        // 1. Create path: creation reply targets server-A, cached `%1` belongs to server-B -> MUST NOT bind until server-A arrives!
        var frame = 0
        let createResult = await RemoteRoomBindPoller.poll(
            attempts: 4,
            delay: .zero,
            isConnected: { true },
            lookup: {
                let pane = frame == 0 ? stalePane : freshPane
                guard
                    inputState.createdSessionBinding(pane: pane, scope: scopeA) != nil,
                    let paneUUID = pane.workspaceIdentity?.paneID else {
                    return nil
                }
                return (hostID: hostID, paneID: paneUUID, displayName: pane.windowName)
            },
            requestRefresh: {
                frame += 1
                inputState.update(
                    .init(
                        pairId: pairID,
                        paneStates: ["%1": freshPane],
                        workspaceIdentity: scopeA,
                        supportsWorkspaceInputIdentity: true
                    )
                )
            }
        )
        #expect(createResult == .ready(hostID: hostID, paneID: freshPaneUUID, displayName: "created"))
        #expect(frame == 1)

        // 2. Fork path: rejects both wrong server incarnation (`stalePane`) and source pane (`sourcePane`), binds only fresh fork in same session!
        var forkFrame = 0
        let forkPanes = [stalePane, sourcePane, freshPane]
        let forkResult = await RemoteRoomBindPoller.poll(
            attempts: 4,
            delay: .zero,
            isConnected: { true },
            lookup: {
                let pane = forkPanes[min(forkFrame, forkPanes.count - 1)]
                guard
                    let identity = pane.workspaceIdentity,
                    identity.isSameSession(as: sourceIdentity),
                    identity.paneID != sourceIdentity.paneID else {
                    return nil
                }
                return (hostID: hostID, paneID: identity.paneID, displayName: pane.windowName)
            },
            requestRefresh: {
                forkFrame += 1
            }
        )
        #expect(forkResult == .ready(hostID: hostID, paneID: freshPaneUUID, displayName: "created"))
        #expect(forkFrame == 2)
    }

    @Test("promoteUnassignedSession preserves sessionID and notesHostID atomically and recovers from concurrent promotion conflict")
    func promoteUnassignedSessionAtomicAndConflictRecovery() async {
        let hostA = UUID()
        let hostB = UUID()
        let sessionID = UUID()
        let paneA = UUID()
        let paneB = UUID()
        let auth = RelayRoomsAuthContext(server: "https://relay.example.com")
        let source = WorkspaceRoomSource.relayAccount(accountID: "acct-promote", auth: auth)

        let existingPromoted = WorkspaceRoom(
            id: sessionID,
            name: "Existing Promoted",
            notesHostID: hostA,
            revision: 2,
            members: [WorkspaceRoomMember(hostID: hostA, paneID: paneA)]
        )
        let afterExtraAssign = WorkspaceRoom(
            id: sessionID,
            name: "Existing Promoted",
            notesHostID: hostA,
            revision: 3,
            members: [
                WorkspaceRoomMember(hostID: hostA, paneID: paneA),
                WorkspaceRoomMember(hostID: hostB, paneID: paneB),
            ]
        )
        let createAttempt = LockIsolated(0)
        let capturedRequests = LockIsolated<[CreateWorkspaceRoomRequest]>([])
        let assignedRequests = LockIsolated<[AssignWorkspaceRoomMemberRequest]>([])

        await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in
                    WorkspaceRoomsSnapshot(accountID: "acct-promote", revision: 2, rooms: [existingPromoted])
                },
                create: { req, _ in
                    capturedRequests.withValue { $0.append(req) }
                    let attempt = createAttempt.withValue {
                        $0 += 1
                        return $0
                    }
                    if attempt == 1 {
                        let created = WorkspaceRoom(
                            id: req.id ?? UUID(),
                            name: req.name,
                            description: req.description,
                            emoji: req.emoji,
                            color: req.color,
                            isPinned: req.isPinned ?? false,
                            notesHostID: req.notesHostID,
                            revision: 1,
                            members: (req.initialMembers ?? []).enumerated().map { idx, m in
                                WorkspaceRoomMember(hostID: m.hostID, paneID: m.paneID, sortOrder: idx)
                            }
                        )
                        return WorkspaceRoomsResponse(
                            snapshot: WorkspaceRoomsSnapshot(accountID: "acct-promote", revision: 1, rooms: [created]),
                            room: created
                        )
                    }
                    throw WorkspaceRoomError(code: .conflict, message: "Room already promoted by another device")
                },
                update: { _, _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Unused") },
                delete: { _, _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Unused") },
                assignMember: { req, _ in
                    assignedRequests.withValue { $0.append(req) }
                    return WorkspaceRoomsResponse(
                        snapshot: WorkspaceRoomsSnapshot(accountID: "acct-promote", revision: 3, rooms: [afterExtraAssign]),
                        room: afterExtraAssign
                    )
                },
                reorder: { _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Unused") }
            )
        } operation: {
            let store = WorkspaceRoomStore()
            store.configureSource(source)
            _ = await store.refresh()

            // 1. First promotion succeeds atomically with exact sessionID, notesHostID, and initialMembers.
            let promoted = try? await store.promoteUnassignedSession(
                sessionID: sessionID,
                hostID: hostA,
                name: "Backend",
                description: "Legacy desc",
                emoji: "🔥",
                color: "blue",
                isPinned: true,
                sessionPaneIDs: [paneA]
            )
            #expect(promoted?.id == sessionID)
            #expect(promoted?.notesHostID == hostA)
            #expect(promoted?.isPinned == true)
            #expect(capturedRequests.value.first?.id == sessionID)
            #expect(capturedRequests.value.first?.notesHostID == hostA)
            #expect(capturedRequests.value.first?.initialMembers?.map(\.agentID) == [AgentID(hostID: hostA, paneID: paneA)])

            // 2. Concurrent conflict reloads existing promoted Room and assigns the additional dragged member.
            let recovered = try? await store.promoteUnassignedSession(
                sessionID: sessionID,
                hostID: hostA,
                name: "Backend",
                sessionPaneIDs: [paneA],
                additionalMember: WorkspaceRoomInitialMember(hostID: hostB, paneID: paneB)
            )
            #expect(recovered?.id == sessionID)
            #expect(recovered?.contains(agentID: AgentID(hostID: hostB, paneID: paneB)) == true)
            #expect(assignedRequests.value.count == 1)
            #expect(assignedRequests.value.first?.targetRoomID == sessionID)
        }
    }

    @Test("claimNotesHostIfUnset fixes notesHostID once and refuses overwriting a concurrent winner")
    func claimNotesHostIfUnsetRespectsFirstWriteAndConflictWinner() async {
        let roomID = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let auth = RelayRoomsAuthContext(server: "https://relay.example.com")
        let source = WorkspaceRoomSource.relayAccount(accountID: "acct-notes", auth: auth)

        let unsetRoom = WorkspaceRoom(id: roomID, name: "Shared", notesHostID: nil, revision: 1)
        let fixedByB = WorkspaceRoom(id: roomID, name: "Shared", notesHostID: hostB, revision: 2)
        let fixedByA = WorkspaceRoom(id: roomID, name: "Shared", notesHostID: hostA, revision: 2)
        let serverState = LockIsolated(unsetRoom)
        let failFirstUpdateWithConflict = LockIsolated(false)

        await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in
                    WorkspaceRoomsSnapshot(accountID: "acct-notes", revision: serverState.value.revision, rooms: [serverState.value])
                },
                create: { _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Unused") },
                update: { _, req, _ in
                    if failFirstUpdateWithConflict.value {
                        failFirstUpdateWithConflict.setValue(false)
                        serverState.setValue(fixedByB)
                        throw WorkspaceRoomError(code: .conflict, message: "Stale revision")
                    }
                    #expect(req.notesHostID == hostA)
                    serverState.setValue(fixedByA)
                    return WorkspaceRoomsResponse(
                        snapshot: WorkspaceRoomsSnapshot(accountID: "acct-notes", revision: fixedByA.revision, rooms: [fixedByA]),
                        room: fixedByA
                    )
                },
                delete: { _, _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Unused") },
                assignMember: { _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Unused") },
                reorder: { _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Unused") }
            )
        } operation: {
            let store = WorkspaceRoomStore()
            store.configureSource(source)
            _ = await store.refresh()

            // Normal first-write claim fixes hostA.
            let claimed = try? await store.claimNotesHostIfUnset(roomID: roomID, hostID: hostA)
            #expect(claimed?.notesHostID == hostA)
            // Idempotent re-claim for same host succeeds without error.
            let idempotent = try? await store.claimNotesHostIfUnset(roomID: roomID, hostID: hostA)
            #expect(idempotent?.notesHostID == hostA)
            // Reclaiming for a different host fails with conflict.
            await #expect(throws: WorkspaceRoomError.self) {
                _ = try await store.claimNotesHostIfUnset(roomID: roomID, hostID: hostB)
            }

            // Concurrent winner conflict: hostB won while hostA attempted to claim -> throws conflict and refreshes hostB.
            let concurrentStore = WorkspaceRoomStore()
            serverState.setValue(unsetRoom)
            concurrentStore.configureSource(source)
            _ = await concurrentStore.refresh(forceFresh: true)
            failFirstUpdateWithConflict.setValue(true)
            await #expect(throws: WorkspaceRoomError.self) {
                _ = try await concurrentStore.claimNotesHostIfUnset(roomID: roomID, hostID: hostA)
            }
            #expect(concurrentStore.room(id: roomID)?.notesHostID == hostB)
        }
    }

    @Test("isAuthoritativeForNotesReconcile stays false during init, offline cache, and credential change")
    func authoritativeForNotesReconcileGuards() async {
        let hostA = UUID()
        let roomID = UUID()
        let ownedRoom = WorkspaceRoom(id: roomID, name: "Notes Room", notesHostID: hostA, revision: 1)
        let auth = RelayRoomsAuthContext(server: "https://relay.example.com")
        let source = WorkspaceRoomSource.relayAccount(accountID: "acct-auth-reconcile", auth: auth)

        let store = WorkspaceRoomStore()
        // 1. Unconfigured initial state -> false
        #expect(!store.isAuthoritativeForNotesReconcile)

        // 2. Configured before authoritative load -> false
        store.configureSource(source)
        #expect(!store.isAuthoritativeForNotesReconcile)

        await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in WorkspaceRoomsSnapshot(accountID: "acct-auth-reconcile", revision: 1, rooms: [ownedRoom]) },
                create: { _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Unused") },
                update: { _, _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Unused") },
                delete: { _, _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Unused") },
                assignMember: { _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Unused") },
                reorder: { _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Unused") }
            )
        } operation: {
            // 3. After authoritative load completes -> true and notesRoomIDs exposes owned Room
            _ = await store.refresh()
            #expect(store.isAuthoritativeForNotesReconcile)
            #expect(store.notesRoomIDs(ownedBy: hostA) == [roomID])
            #expect(store.notesRoomIDs(ownedBy: UUID()).isEmpty)

            // 4. During credential transition -> false immediately
            store.beginRelayCredentialChange()
            #expect(!store.isAuthoritativeForNotesReconcile)
            store.finishRelayCredentialChange(validatedAccountID: "acct-auth-reconcile", serverURL: "https://relay.example.com")
            _ = await store.refresh()
            #expect(store.isAuthoritativeForNotesReconcile)
        }

        // 5. Offline failure flips back to false
        await withDependencies {
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in throw WorkspaceRoomError(code: .offline, message: "Offline") },
                create: { _, _ in throw WorkspaceRoomError(code: .offline, message: "Offline") },
                update: { _, _, _ in throw WorkspaceRoomError(code: .offline, message: "Offline") },
                delete: { _, _, _ in throw WorkspaceRoomError(code: .offline, message: "Offline") },
                assignMember: { _, _ in throw WorkspaceRoomError(code: .offline, message: "Offline") },
                reorder: { _, _ in throw WorkspaceRoomError(code: .offline, message: "Offline") }
            )
        } operation: {
            _ = await store.refresh(forceFresh: true)
            #expect(!store.isAuthoritativeForNotesReconcile)
        }
    }

    @Test("Repeated promoteUnassignedSession on conflict absorbs remaining unclaimed panes without stealing members of other Rooms (#9)")
    func repeatedPromotionConflictAbsorbsRemainingUnclaimedPanes() async throws {
        let hostA = UUID()
        let hostB = UUID()
        let sessionID = UUID()
        let otherRoomID = UUID()
        let existingPane = UUID()
        let movedToOtherPane = UUID()
        let newUnclaimedPane = UUID()
        let draggedFromHostB = UUID()

        final class ServerBox: @unchecked Sendable {
            var rooms: [WorkspaceRoom]
            var revision = 1
            init(rooms: [WorkspaceRoom]) {
                self.rooms = rooms
            }
        }
        let server = ServerBox(rooms: [
            WorkspaceRoom(
                id: sessionID,
                name: "Promoted Session",
                notesHostID: hostA,
                members: [WorkspaceRoomMember(hostID: hostA, paneID: existingPane)]
            ),
            WorkspaceRoom(
                id: otherRoomID,
                name: "Other Room",
                notesHostID: hostA,
                members: [WorkspaceRoomMember(hostID: hostA, paneID: movedToOtherPane)]
            ),
        ])

        let store = WorkspaceRoomStore()
        store.configureSource(.localHost(hostID: hostA))
        store.configureTransports(
            localHost: WorkspaceRoomHostTransport { request in
                switch request.operation {
                case .list:
                    return WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(revision: server.revision, rooms: server.rooms))
                case let .create(create):
                    if let requestedID = create.id, server.rooms.contains(where: { $0.id == requestedID }) {
                        throw WorkspaceRoomError(code: .conflict, message: "Room already exists.")
                    }
                    fatalError("Unexpected create")
                case let .assignMember(assign):
                    let member = WorkspaceRoomMember(hostID: assign.hostID, paneID: assign.paneID)
                    for idx in server.rooms.indices {
                        server.rooms[idx].members.removeAll { $0.agentID == member.agentID }
                    }
                    if let targetID = assign.targetRoomID, let idx = server.rooms.firstIndex(where: { $0.id == targetID }) {
                        server.rooms[idx].members.append(member)
                    }
                    server.revision += 1
                    return WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(revision: server.revision, rooms: server.rooms))
                case .update,
                     .delete,
                     .reorder:
                    fatalError("Unused")
                }
            },
            remoteHostProvider: nil
        )
        _ = await store.refresh()

        let promoted = try await store.promoteUnassignedSession(
            sessionID: sessionID,
            hostID: hostA,
            name: "Promoted Session",
            sessionPaneIDs: [existingPane, movedToOtherPane, newUnclaimedPane],
            additionalMember: WorkspaceRoomInitialMember(hostID: hostB, paneID: draggedFromHostB)
        )

        #expect(promoted.id == sessionID)
        let memberIDs = Set(promoted.members.map(\.agentID))
        #expect(memberIDs.contains(AgentID(hostID: hostA, paneID: existingPane)))
        #expect(memberIDs.contains(AgentID(hostID: hostA, paneID: newUnclaimedPane)))
        #expect(memberIDs.contains(AgentID(hostID: hostB, paneID: draggedFromHostB)))
        // Pane already moved to `otherRoomID` MUST NOT be stolen back by repeated promotion.
        #expect(!memberIDs.contains(AgentID(hostID: hostA, paneID: movedToOtherPane)))
        #expect(store.room(id: otherRoomID)?.contains(agentID: AgentID(hostID: hostA, paneID: movedToOtherPane)) == true)
    }

    @Test("ViewerRelayClient.sendCommand accepts .pane binding for CloseTerminalTab(scope: .pane) and preserves .window binding (#3)")
    @MainActor
    func viewerRelayClientCloseTerminalTabPaneAndWindowBindings() async {
        let hostID = UUID()
        let sessionID = UUID()
        let windowID = UUID()
        let pane1ID = UUID()
        let pane2ID = UUID()
        let id1 = WorkspacePaneIdentity(serverID: "7:70", sessionID: sessionID, windowID: windowID, paneID: pane1ID)
        let id2 = WorkspacePaneIdentity(serverID: "7:70", sessionID: sessionID, windowID: windowID, paneID: pane2ID)
        let state = SessionStateMessage(
            pairId: "pair-close",
            paneStates: [
                "%1": PaneState(paneId: "%1", sessionName: "shared", tmuxWindowId: "@1", workspaceIdentity: id1),
                "%2": PaneState(paneId: "%2", sessionName: "shared", tmuxWindowId: "@1", workspaceIdentity: id2),
            ],
            workspaceIdentity: WorkspaceIdentityScope(hostID: hostID, serverID: "7:70"),
            hasAuthoritativePaneSnapshot: true,
            supportsWorkspaceInputIdentity: true,
            supportsGuardedTerminalTabClose: true
        )

        let client = ViewerRelayClient()
        client.simulateConnectedSessionStateForTesting(state)
        var capturedCommands: [CommandMessage] = []
        client.testCommandHandler = { command in
            capturedCommands.append(command)
            return CommandResponseMessage.success(for: command.id)
        }

        // 1. Single-pane close inside shared window with `.pane` binding succeeds and forwards `%1`'s exact identity.
        let paneBinding = client.workspaceInputState.binding(paneID: "%1")
        let paneResult = await client.sendCommand(
            CloseTerminalTab(sessionName: "shared", windowID: "@1", scope: .pane, paneID: "%1"),
            paneId: "%1",
            inputBinding: paneBinding
        )
        #expect((try? paneResult.get())?.success == true)
        #expect(capturedCommands.count == 1)
        #expect(capturedCommands.first?.expectedWorkspacePane == id1)

        // 2. Wrong pane binding fails closed before sending.
        let wrongPaneResult = await client.sendCommand(
            CloseTerminalTab(sessionName: "shared", windowID: "@1", scope: .pane, paneID: "%1"),
            paneId: "%1",
            inputBinding: client.workspaceInputState.binding(paneID: "%2")
        )
        if case .success = wrongPaneResult {
            Issue.record("Mismatched pane binding must fail closed")
        }
        #expect(capturedCommands.count == 1)

        // 3. Preserved path: `.window` close still validates `.window` binding cleanly.
        let windowBinding = client.workspaceInputState.windowBinding(target: "@1")
        let windowResult = await client.sendCommand(
            CloseTerminalTab(sessionName: "shared", windowID: "@1", scope: .window),
            paneId: "",
            inputBinding: windowBinding
        )
        #expect((try? windowResult.get())?.success == true)
        #expect(capturedCommands.count == 2)
        #expect(capturedCommands.last?.expectedWorkspacePane?.isSameWindow(as: id1) == true)
    }

    @Test("Concurrent promotion never steals a sibling pane claimed by another Room before commit or mid-recovery (#9)")
    @MainActor
    func concurrentPromotionNeverStealsClaimedSiblingPane() async throws {
        let hostA = UUID()
        let hostB = UUID()
        let sessionID = UUID()
        let roomPID = UUID()
        let roomQID = UUID()
        let paneU1 = UUID()
        let paneU2 = UUID()
        let draggedD = UUID()

        final class MockServer: @unchecked Sendable {
            var rooms: [WorkspaceRoom]
            var revision = 1
            var createCalls = 0
            init(rooms: [WorkspaceRoom]) {
                self.rooms = rooms
            }
        }

        // Scenario A: U1 is concurrently claimed by Room Q before createRoom commits;
        // D is explicitly dragged from Room P. Only D has allowReassign == true, so U1 stays in Q!
        let serverA = MockServer(rooms: [
            WorkspaceRoom(id: roomPID, name: "P", notesHostID: hostB, members: [WorkspaceRoomMember(hostID: hostB, paneID: draggedD)]),
            WorkspaceRoom(id: roomQID, name: "Q", notesHostID: hostA, members: [WorkspaceRoomMember(hostID: hostA, paneID: paneU1)]),
        ])
        let storeA = WorkspaceRoomStore()
        storeA.configureSource(.localHost(hostID: hostA))
        storeA.configureTransports(
            localHost: WorkspaceRoomHostTransport { req in
                switch req.operation {
                case .list:
                    return WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(revision: serverA.revision, rooms: serverA.rooms))
                case let .create(create):
                    serverA.createCalls += 1
                    let members = create.initialMembers ?? []
                    for member in members where serverA.rooms.contains(where: { $0.contains(agentID: member.agentID) }) {
                        let allowed = member.allowReassign ?? (create.allowReassignExistingMembers == true)
                        guard allowed else {
                            throw WorkspaceRoomError(code: .conflict, message: "Member already claimed")
                        }
                    }
                    let moving = Set(members.map(\.agentID))
                    for idx in serverA.rooms.indices {
                        serverA.rooms[idx].members.removeAll { moving.contains($0.agentID) }
                    }
                    let created = WorkspaceRoom(
                        id: create.id ?? UUID(),
                        name: create.name,
                        notesHostID: create.notesHostID,
                        members: members.map { WorkspaceRoomMember(hostID: $0.hostID, paneID: $0.paneID) }
                    )
                    serverA.rooms.append(created)
                    serverA.revision += 1
                    return WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(revision: serverA.revision, rooms: serverA.rooms), room: created)
                default:
                    fatalError("Unexpected op")
                }
            },
            remoteHostProvider: nil
        )
        let promotedA = try await storeA.promoteUnassignedSession(
            sessionID: sessionID,
            hostID: hostA,
            name: "Promoted",
            sessionPaneIDs: [paneU1, paneU2],
            additionalMember: WorkspaceRoomInitialMember(hostID: hostB, paneID: draggedD)
        )
        #expect(serverA.createCalls == 2)
        #expect(promotedA.contains(hostID: hostA, paneID: paneU2))
        #expect(promotedA.contains(hostID: hostB, paneID: draggedD))
        #expect(!promotedA.contains(hostID: hostA, paneID: paneU1))
        #expect(storeA.room(id: roomQID)?.contains(hostID: hostA, paneID: paneU1) == true)
        #expect(storeA.room(id: roomPID)?.contains(hostID: hostB, paneID: draggedD) == false)

        // Scenario B: Room already promoted concurrently; U1 gets claimed by Room Q right before
        // its assignMember commits -> enforceCurrentSource: true rejects stealing U1 and still assigns U2 + D.
        let serverB = MockServer(rooms: [
            WorkspaceRoom(id: sessionID, name: "Promoted", notesHostID: hostA, members: []),
            WorkspaceRoom(id: roomPID, name: "P", notesHostID: hostB, members: [WorkspaceRoomMember(hostID: hostB, paneID: draggedD)]),
            WorkspaceRoom(id: roomQID, name: "Q", notesHostID: hostA, members: []),
        ])
        let storeB = WorkspaceRoomStore()
        storeB.configureSource(.localHost(hostID: hostA))
        storeB.configureTransports(
            localHost: WorkspaceRoomHostTransport { req in
                switch req.operation {
                case .list:
                    return WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(revision: serverB.revision, rooms: serverB.rooms))
                case .create:
                    throw WorkspaceRoomError(code: .conflict, message: "Already exists")
                case let .assignMember(assign):
                    if assign.paneID == paneU1, let qIdx = serverB.rooms.firstIndex(where: { $0.id == roomQID }) {
                        if !serverB.rooms[qIdx].contains(hostID: hostA, paneID: paneU1) {
                            serverB.rooms[qIdx].members.append(WorkspaceRoomMember(hostID: hostA, paneID: paneU1))
                            serverB.revision += 1
                        }
                    }
                    let agentID = AgentID(hostID: assign.hostID, paneID: assign.paneID)
                    let currentSource = serverB.rooms.first(where: { $0.contains(agentID: agentID) })?.id
                    if assign.hasExpectedSourceRoom, currentSource != assign.expectedSourceRoomID {
                        throw WorkspaceRoomError(code: .conflict, message: "Source changed")
                    }
                    for idx in serverB.rooms.indices {
                        serverB.rooms[idx].members.removeAll { $0.agentID == agentID }
                    }
                    if let targetID = assign.targetRoomID, let idx = serverB.rooms.firstIndex(where: { $0.id == targetID }) {
                        serverB.rooms[idx].members.append(WorkspaceRoomMember(hostID: assign.hostID, paneID: assign.paneID))
                    }
                    serverB.revision += 1
                    return WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(revision: serverB.revision, rooms: serverB.rooms))
                default:
                    fatalError("Unexpected op")
                }
            },
            remoteHostProvider: nil
        )
        let promotedB = try await storeB.promoteUnassignedSession(
            sessionID: sessionID,
            hostID: hostA,
            name: "Promoted",
            sessionPaneIDs: [paneU1, paneU2],
            additionalMember: WorkspaceRoomInitialMember(hostID: hostB, paneID: draggedD)
        )
        #expect(promotedB.contains(hostID: hostA, paneID: paneU2))
        #expect(promotedB.contains(hostID: hostB, paneID: draggedD))
        #expect(!promotedB.contains(hostID: hostA, paneID: paneU1))
        #expect(storeB.room(id: roomQID)?.contains(hostID: hostA, paneID: paneU1) == true)
    }

    @Test("allowsNotesStorageHost restricts self-hosted open mode to the authoritative owner Host while keeping hosted multi-Mac choice (#11)")
    @MainActor
    func allowsNotesStorageHostSelfHostedVsHosted() {
        let hostA = UUID()
        let hostB = UUID()
        let store = WorkspaceRoomStore()

        // 1. Self-hosted local primary Mac A: unclaimed Room allows only local Mac A;
        //    promoted Room already fixed to paired Mac B (`fixedNotesHostID: hostB`) remains accessible (#11).
        store.configureSource(.localHost(hostID: hostA), hostScope: .unrestricted)
        #expect(store.allowsNotesStorageHost(hostID: hostA, pairID: nil))
        #expect(!store.allowsNotesStorageHost(hostID: hostB, pairID: "pair-b"))
        #expect(store.allowsNotesStorageHost(hostID: hostB, pairID: "pair-b", fixedNotesHostID: hostB))
        #expect(!store.allowsNotesStorageHost(hostID: hostA, pairID: nil, fixedNotesHostID: hostB))

        // 2. Self-hosted viewer using primary remote Mac A: unclaimed Room allows only pair-a / hostA,
        //    while promoted Room fixed to hostB remains accessible on pair-b (#11).
        store.configureSource(.primaryRemoteHost(pairID: "pair-a", hostID: hostA, hostName: "Mac A"), hostScope: .unrestricted)
        #expect(store.allowsNotesStorageHost(hostID: hostA, pairID: "pair-a"))
        #expect(!store.allowsNotesStorageHost(hostID: hostB, pairID: "pair-b"))
        #expect(!store.allowsNotesStorageHost(hostID: hostA, pairID: nil))
        #expect(store.allowsNotesStorageHost(hostID: hostB, pairID: "pair-b", fixedNotesHostID: hostB))

        // 3. Preserved path: hosted Relay account allows all online Macs in the same account scope.
        store.configureSource(
            .relayAccount(accountID: "acct-1", auth: RelayRoomsAuthContext(server: "https://relay.example.com")),
            hostScope: WorkspaceRoomHostScope(allowsLocalHost: true, allowedRemotePairIDs: ["pair-b"])
        )
        #expect(store.allowsNotesStorageHost(hostID: hostA, pairID: nil))
        #expect(store.allowsNotesStorageHost(hostID: hostB, pairID: "pair-b"))
        #expect(!store.allowsNotesStorageHost(hostID: UUID(), pairID: "pair-other-account"))
    }

    @Test("isAuthoritativeForNotesReconcile pauses pruning while a hint-triggered refresh is in flight and resumes once caught up (#11)")
    @MainActor
    func isAuthoritativeForNotesReconcilePausesDuringHintRefresh() async {
        let promotedID = UUID()
        let hostB = UUID()
        let snap1 = WorkspaceRoomsSnapshot(accountID: "acct-1", revision: 1, rooms: [])
        let snap2 = WorkspaceRoomsSnapshot(
            accountID: "acct-1",
            revision: 2,
            rooms: [WorkspaceRoom(id: promotedID, name: "Promoted", notesHostID: hostB, members: [])]
        )
        let callCount = LockIsolated(0)
        let refresh2Entered = AsyncStream<Void>.makeStream()
        let releaseRefresh2 = AsyncStream<Void>.makeStream()
        defer {
            refresh2Entered.continuation.finish()
            releaseRefresh2.continuation.finish()
        }

        await withDependencies {
            $0[RelayRoomsClient.self].list = { _ in
                let call = callCount.withValue { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    return snap1
                }
                refresh2Entered.continuation.yield()
                for await _ in releaseRefresh2.stream {
                    break
                }
                return snap2
            }
        } operation: {
            let store = WorkspaceRoomStore()
            let stateChanges = LockIsolated(0)
            store.onNotesReconcileStateChanged = {
                stateChanges.withValue { $0 += 1 }
            }
            store.configureSource(
                .relayAccount(
                    accountID: "acct-1",
                    auth: RelayRoomsAuthContext(server: "https://relay.example.com", expectedAccountID: "acct-1")
                )
            )
            _ = await store.refresh(forceFresh: true)
            #expect(store.isAuthoritativeForNotesReconcile)
            let beforeHintChanges = stateChanges.value

            // Higher revision hint arrives (e.g. Host A promoted Host B's session):
            // pruning MUST immediately pause until rev 2 finishes loading!
            store.handleRevisionHint(2)
            #expect(!store.isAuthoritativeForNotesReconcile)
            for await _ in refresh2Entered.stream {
                break
            }
            #expect(!store.isAuthoritativeForNotesReconcile)

            // Release rev 2 refresh -> authoritative pruning resumes with the promoted Room present!
            releaseRefresh2.continuation.finish()
            let deadline = ContinuousClock.now + .seconds(2)
            while !store.isAuthoritativeForNotesReconcile && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(store.isAuthoritativeForNotesReconcile)
            #expect(store.room(id: promotedID) != nil)
            #expect(stateChanges.value > beforeHintChanges)
        }
    }

    @Test("promoteUnassignedSession rejects with .conflict when Primary Host switches during remote Notes pin (#11)")
    @MainActor
    func promoteUnassignedSessionRejectsWhenSourceSwitchedBeforeCommit() async throws {
        let hostA = UUID()
        let hostB = UUID()
        let hostC = UUID()
        let sessionID = UUID()
        let hostCCreateCount = LockIsolated(0)

        let store = WorkspaceRoomStore()
        store.configureTransports(
            localHost: WorkspaceRoomHostTransport { request in
                if case .create = request.operation, request.expectedHostID == hostC {
                    hostCCreateCount.withValue { $0 += 1 }
                }
                return WorkspaceRoomsResponse(
                    hostID: request.expectedHostID ?? hostC,
                    snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: [])
                )
            },
            remoteHostProvider: nil
        )
        store.configureSource(.localHost(hostID: hostA))
        let frozenToken = store.captureSourceToken()
        #expect(frozenToken.sourceKey == "local:\(hostA.uuidString)")

        // User switches Primary Host from A to C while remote Notes pin is in flight!
        store.configureSource(.localHost(hostID: hostC))

        do {
            _ = try await store.promoteUnassignedSession(
                sessionID: sessionID,
                hostID: hostB,
                name: "Session B",
                sessionPaneIDs: [UUID()],
                expectedSourceGeneration: frozenToken.generation
            )
            Issue.record("Expected conflict when Room storage switched during promotion")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .conflict)
        }
        #expect(hostCCreateCount.value == 0)
    }

    @Test("ViewerRelayClient gates promotion pin/unpin operations on hostSupportsWorkspaceRooms so v3.1.65 Hosts cannot falsely succeed (#11)")
    @MainActor
    func viewerRelayClientGatesPromotionPinOnHostSupportsWorkspaceRooms() async {
        let roomID = UUID()
        let sourceKey = "local:\(UUID().uuidString)"

        // Simulate a v3.1.65 Host: roomNotesRevision != nil (hostSupportsRoomNotes == true), supportsWorkspaceRooms == false.
        let legacyState = SessionStateMessage(
            pairId: "pair-legacy",
            paneStates: [:],
            roomNotesRevision: UUID(),
            supportsWorkspaceRooms: false
        )
        let client = ViewerRelayClient()
        client.simulateConnectedSessionStateForTesting(legacyState)
        let sentCount = LockIsolated(0)
        client.testCommandHandler = { command in
            sentCount.withValue { $0 += 1 }
            return CommandResponseMessage.success(for: command.id)
        }

        let pinResult = await client.sendCommand(
            ManageRoomNotes(roomID: roomID, operation: .pinPromotionSource(sourceKey: sourceKey), workspaceSourceKey: sourceKey),
            paneId: ""
        )
        if case .success = pinResult {
            Issue.record("Expected legacy Host without supportsWorkspaceRooms to reject .pinPromotionSource")
        }
        let unpinResult = await client.sendCommand(
            ManageRoomNotes(roomID: roomID, operation: .unpinPromotionSource(sourceKey: sourceKey), workspaceSourceKey: sourceKey),
            paneId: ""
        )
        if case .success = unpinResult {
            Issue.record("Expected legacy Host without supportsWorkspaceRooms to reject .unpinPromotionSource")
        }
        let legacyFlagResult = await client.sendCommand(
            ManageRoomNotes(roomID: roomID, operation: .list, workspaceSourceKey: sourceKey, pinExternalWorkspaceSource: true),
            paneId: ""
        )
        if case .success = legacyFlagResult {
            Issue.record("Expected legacy Host without supportsWorkspaceRooms to reject pinExternalWorkspaceSource flag")
        }
        #expect(sentCount.value == 0)

        // Preserved path: ordinary `.list` still succeeds on v3.1.65 Hosts, and `.pinPromotionSource` succeeds on updated Hosts!
        let plainList = await client.sendCommand(
            ManageRoomNotes(roomID: roomID, operation: .list),
            paneId: ""
        )
        if case let .failure(error) = plainList {
            Issue.record("Expected plain .list to remain allowed on legacy Host: \(error)")
        }
        #expect(sentCount.value == 1)

        let updatedState = SessionStateMessage(
            pairId: "pair-updated",
            paneStates: [:],
            roomNotesRevision: UUID(),
            supportsWorkspaceRooms: true
        )
        client.simulateConnectedSessionStateForTesting(updatedState)
        let updatedPin = await client.sendCommand(
            ManageRoomNotes(roomID: roomID, operation: .pinPromotionSource(sourceKey: sourceKey), workspaceSourceKey: sourceKey),
            paneId: ""
        )
        if case let .failure(error) = updatedPin {
            Issue.record("Expected updated Host with supportsWorkspaceRooms to allow .pinPromotionSource: \(error)")
        }
        #expect(sentCount.value == 2)
    }

    @Test("Revision hints are strictly isolated by active source and push channel so unrelated Hosts cannot poison Notes reconciliation (#11)")
    @MainActor
    func revisionHintsStrictlyIsolatedByActiveSourceAndChannel() async throws {
        let hostA = UUID()
        let hostB = UUID()
        let hostC = UUID()

        // 1. ViewerRelayClient SessionStateMessage.workspaceRoomsRevision NEVER triggers Relay WS `onRoomsChanged`.
        let client = ViewerRelayClient()
        let relayPushRevisions = LockIsolated<[Int]>([])
        client.onRoomsChanged = { revision in
            relayPushRevisions.withValue { $0.append(revision) }
        }
        client.simulateConnectedSessionStateForTesting(
            SessionStateMessage(
                pairId: "pair-b",
                paneStates: [:],
                supportsWorkspaceRooms: true,
                workspaceRoomsRevision: 77
            )
        )
        #expect(relayPushRevisions.value.isEmpty)
        #expect(client.hostWorkspaceRoomsRevision == 77)

        // 2. `.localHost` ignores all remote revision hints (both Relay push and remote Host session-state).
        let localStore = WorkspaceRoomStore(
            localHostTransport: WorkspaceRoomHostTransport { _ in
                WorkspaceRoomsResponse(hostID: hostA, snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: []))
            }
        )
        localStore.configureSource(.localHost(hostID: hostA))
        _ = await localStore.refresh(forceFresh: true)
        #expect(localStore.isAuthoritativeForNotesReconcile)
        localStore.handleRevisionHint(100, fromPairID: "pair-b", isRelayPush: true)
        localStore.handleRevisionHint(100, fromPairID: "pair-b", isRelayPush: false)
        localStore.handleRemoteHostSessionState(
            pairID: "pair-b",
            hostID: hostB,
            hostName: "Host B",
            supportsWorkspaceRooms: true,
            revision: 100
        )
        #expect(localStore.isAuthoritativeForNotesReconcile)

        // 3. `.primaryRemoteHost(pair-a)` ignores non-primary Host C AND ignores Relay WS pushes.
        let primaryRefreshCount = LockIsolated(0)
        let primaryStore = WorkspaceRoomStore(
            remoteHostTransportProvider: { pairID in
                guard pairID == "pair-a" else { return nil }
                return WorkspaceRoomHostTransport { _ in
                    let count = primaryRefreshCount.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    return WorkspaceRoomsResponse(
                        hostID: hostA,
                        snapshot: WorkspaceRoomsSnapshot(revision: count, rooms: [])
                    )
                }
            }
        )
        primaryStore.configureSource(.primaryRemoteHost(pairID: "pair-a", hostID: hostA, hostName: "Host A"))
        _ = await primaryStore.refresh(forceFresh: true)
        #expect(primaryStore.isAuthoritativeForNotesReconcile)
        primaryStore.handleRemoteHostSessionState(
            pairID: "pair-c",
            hostID: hostC,
            hostName: "Host C",
            supportsWorkspaceRooms: true,
            revision: 99
        )
        primaryStore.handleRevisionHint(99, fromPairID: "pair-a", isRelayPush: true)
        primaryStore.handleRevisionHint(99, fromPairID: "pair-c", isRelayPush: false)
        #expect(primaryStore.isAuthoritativeForNotesReconcile)
        #expect(primaryRefreshCount.value == 1)

        // Preserved path: Primary Host A's own SessionState revision triggers refresh cleanly.
        primaryStore.handleRemoteHostSessionState(
            pairID: "pair-a",
            hostID: hostA,
            hostName: "Host A",
            supportsWorkspaceRooms: true,
            revision: 2
        )
        let deadline = ContinuousClock.now + .seconds(2)
        while primaryStore.snapshot.revision < 2 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(primaryStore.snapshot.revision == 2)
        #expect(primaryStore.isAuthoritativeForNotesReconcile)

        // 4. `.relayAccount` ignores non-Relay Host SQLite hints (`isRelayPush: false`) while keeping Relay WS hints (`isRelayPush: true`).
        let relaySnapshotRevision = LockIsolated(1)
        try await withDependencies {
            $0[RelayRoomsClient.self].list = { _ in
                WorkspaceRoomsSnapshot(accountID: "acct-1", revision: relaySnapshotRevision.value, rooms: [])
            }
        } operation: {
            let relayStore = WorkspaceRoomStore()
            relayStore.configureSource(
                .relayAccount(accountID: "acct-1", auth: RelayRoomsAuthContext(server: "https://relay.example.com")),
                hostScope: WorkspaceRoomHostScope(allowsLocalHost: true, allowedRemotePairIDs: ["pair-b"])
            )
            _ = await relayStore.refresh(forceFresh: true)
            #expect(relayStore.isAuthoritativeForNotesReconcile)
            relayStore.handleRevisionHint(500, fromPairID: "pair-b", isRelayPush: false)
            #expect(relayStore.isAuthoritativeForNotesReconcile)

            relaySnapshotRevision.setValue(2)
            relayStore.handleRevisionHint(2, fromPairID: "pair-b", isRelayPush: true)
            let relayDeadline = ContinuousClock.now + .seconds(2)
            while relayStore.snapshot.revision < 2 && ContinuousClock.now < relayDeadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(relayStore.snapshot.revision == 2)
            #expect(relayStore.isAuthoritativeForNotesReconcile)
        }
    }

    @Test("promoteUnassignedSession reports .unavailable (not .conflict) when source switches AFTER server committed (#11)")
    @MainActor
    func promoteUnassignedSessionPostCommitSourceSwitchReturnsUnavailable() async throws {
        let hostA = UUID()
        let hostB = UUID()
        let hostC = UUID()
        let sessionID = UUID()
        let serverCommitted = AsyncStream<Void>.makeStream()
        let releaseResponse = AsyncStream<Void>.makeStream()
        defer {
            serverCommitted.continuation.finish()
            releaseResponse.continuation.finish()
        }

        let store = WorkspaceRoomStore()
        store.configureTransports(
            localHost: WorkspaceRoomHostTransport { _ in
                serverCommitted.continuation.yield()
                for await _ in releaseResponse.stream {
                    break
                }
                let created = WorkspaceRoom(id: sessionID, name: "Session B", notesHostID: hostB, members: [])
                return WorkspaceRoomsResponse(
                    hostID: hostA,
                    snapshot: WorkspaceRoomsSnapshot(revision: 2, rooms: [created]),
                    room: created
                )
            },
            remoteHostProvider: nil
        )
        store.configureSource(.localHost(hostID: hostA))
        let token = store.captureSourceToken()

        let promoteTask = Task { @MainActor in
            try await store.promoteUnassignedSession(
                sessionID: sessionID,
                hostID: hostB,
                name: "Session B",
                sessionPaneIDs: [UUID()],
                expectedSourceGeneration: token.generation
            )
        }
        for await _ in serverCommitted.stream {
            break
        }
        // Switch source AFTER the request already executed and committed on Host A.
        store.configureSource(.localHost(hostID: hostC))
        releaseResponse.continuation.finish()

        do {
            _ = try await promoteTask.value
            Issue.record("Expected .unavailable error after post-commit source switch")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .unavailable)
            #expect(!error.isBeforeSend)
            #expect(!WorkspaceRoomStore.isDefinitiveNonCommitPromotionError(error))
        }
    }

    @Test("Pre-send .offline/.unavailable mutation failures mark isBeforeSend while post-send failures stay ambiguous (#11)")
    @MainActor
    func preSendMutationFailuresDistinguishedFromPostSendAmbiguousFailures() async throws {
        // Wire compatibility: JSON encoding omits `isBeforeSend` and decoded server errors default to `false`.
        let preSendWire = WorkspaceRoomError(code: .offline, message: "Offline", isBeforeSend: true)
        let encoded = try JSONEncoder().encode(preSendWire)
        let decoded = try JSONDecoder().decode(WorkspaceRoomError.self, from: encoded)
        #expect(decoded == WorkspaceRoomError(code: .offline, message: "Offline"))
        #expect(!decoded.isBeforeSend)
        #expect(!WorkspaceRoomStore.isDefinitiveNonCommitPromotionError(decoded))
        #expect(WorkspaceRoomStore.isDefinitiveNonCommitPromotionError(preSendWire))

        let hostA = UUID()
        let hostB = UUID()
        let createAttempts = LockIsolated(0)

        let store = WorkspaceRoomStore()
        store.configureTransports(
            localHost: nil,
            remoteHostProvider: { _ in
                WorkspaceRoomHostTransport { request in
                    if case .create = request.operation {
                        createAttempts.withValue { $0 += 1 }
                        throw WorkspaceRoomError(code: .offline, message: "Timed out after sending")
                    }
                    return WorkspaceRoomsResponse(hostID: hostA, snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: []))
                }
            }
        )

        // 1. Unconfigured source -> pre-send `.offline`.
        do {
            _ = try await store.promoteUnassignedSession(
                sessionID: UUID(),
                hostID: hostB,
                name: "Unconfigured",
                sessionPaneIDs: [UUID()]
            )
            Issue.record("Expected pre-send .offline for .unconfigured")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .offline)
            #expect(error.isBeforeSend)
            #expect(WorkspaceRoomStore.isDefinitiveNonCommitPromotionError(error))
        }

        // 2. Local host without transport -> pre-send `.unavailable`.
        store.configureSource(.localHost(hostID: hostA))
        do {
            _ = try await store.promoteUnassignedSession(
                sessionID: UUID(),
                hostID: hostB,
                name: "NoLocalTransport",
                sessionPaneIDs: [UUID()]
            )
            Issue.record("Expected pre-send .unavailable when localHostTransport is nil")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .unavailable)
            #expect(error.isBeforeSend)
            #expect(WorkspaceRoomStore.isDefinitiveNonCommitPromotionError(error))
        }

        // 3. Primary remote host disconnects before send (read-only cache) -> pre-send `.offline`, 0 RPCs!
        store.configureSource(.primaryRemoteHost(pairID: "pair-a", hostID: hostA, hostName: "Host A"))
        _ = await store.refresh(forceFresh: true)
        store.handleRemoteHostDisconnected(pairID: "pair-a")
        do {
            _ = try await store.promoteUnassignedSession(
                sessionID: UUID(),
                hostID: hostB,
                name: "PrimaryDisconnected",
                sessionPaneIDs: [UUID()]
            )
            Issue.record("Expected pre-send .offline when Primary disconnected before send")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .offline)
            #expect(error.isBeforeSend)
            #expect(WorkspaceRoomStore.isDefinitiveNonCommitPromotionError(error))
        }
        #expect(createAttempts.value == 0)

        // 4. Preserved path: Primary online, `.create` RPC actually sent and fails with `.offline` -> ambiguous!
        _ = await store.refresh(forceFresh: true)
        do {
            _ = try await store.promoteUnassignedSession(
                sessionID: UUID(),
                hostID: hostB,
                name: "PostSendTimeout",
                sessionPaneIDs: [UUID()]
            )
            Issue.record("Expected post-send .offline")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .offline)
            #expect(!error.isBeforeSend)
            #expect(!WorkspaceRoomStore.isDefinitiveNonCommitPromotionError(error))
        }
        #expect(createAttempts.value == 1)
    }

    @Test("PendingRemoteNoteUnpin queue persists across restarts, retains on failed drain, and clears on delivery or superseding promotion (#11)")
    @MainActor
    func pendingRemoteNoteUnpinQueueLifecycle() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-pending-unpins-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let room1 = UUID()
        let room2 = UUID()
        let pin1 = UUID()
        let pin1Retry = UUID()
        let pin2 = UUID()
        let entry1 = PendingRemoteNoteUnpin(pairID: "pair-b", roomID: room1, sourceKey: "local:A", pinID: pin1)
        let entry1Retry = PendingRemoteNoteUnpin(pairID: "pair-b", roomID: room1, sourceKey: "local:A", pinID: pin1Retry)
        let entry2 = PendingRemoteNoteUnpin(pairID: "pair-c", roomID: room2, sourceKey: "local:A", pinID: pin2)

        let store = WorkspaceRoomStore(cacheDirectory: tempDir)
        store.enqueuePendingRemoteNoteUnpin(entry1)
        store.enqueuePendingRemoteNoteUnpin(entry1) // deduplicates identical pinID
        store.enqueuePendingRemoteNoteUnpin(entry1Retry) // distinct pinID for same room stays distinct
        store.enqueuePendingRemoteNoteUnpin(entry2)
        #expect(store.pendingRemoteNoteUnpins().count == 3)

        // Persists across cold restart with pinIDs intact.
        let reloaded = WorkspaceRoomStore(cacheDirectory: tempDir)
        #expect(reloaded.pendingRemoteNoteUnpins(forPairID: "pair-b") == [entry1, entry1Retry])
        #expect(reloaded.pendingRemoteNoteUnpins(forPairID: "pair-c") == [entry2])

        // Failed drain retains entries.
        await reloaded.drainPendingRemoteNoteUnpins(forPairID: "pair-b") { _ in false }
        #expect(reloaded.pendingRemoteNoteUnpins(forPairID: "pair-b") == [entry1, entry1Retry])

        // Successful drain clears each matching pinID from memory and disk.
        let delivered = LockIsolated<[PendingRemoteNoteUnpin]>([])
        await reloaded.drainPendingRemoteNoteUnpins(forPairID: "pair-b") { entry in
            delivered.withValue { $0.append(entry) }
            return true
        }
        #expect(delivered.value == [entry1, entry1Retry])
        #expect(reloaded.pendingRemoteNoteUnpins(forPairID: "pair-b").isEmpty)

        // Unpair clear removes remaining entries cleanly.
        let afterDrain = WorkspaceRoomStore(cacheDirectory: tempDir)
        #expect(afterDrain.pendingRemoteNoteUnpins() == [entry2])
        afterDrain.clearPendingRemoteNoteUnpins(forPairID: "pair-c")
        #expect(afterDrain.pendingRemoteNoteUnpins().isEmpty)
        let afterUnpair = WorkspaceRoomStore(cacheDirectory: tempDir)
        #expect(afterUnpair.pendingRemoteNoteUnpins().isEmpty)
    }

    @Test("authoritativeSnapshotRequestEpoch distinguishes pre-barrier in-flight refreshes from post-barrier refreshes, mutations, and local pushes (#11)")
    @MainActor
    func authoritativeSnapshotRequestEpochTracksFreshnessBarriers() async throws {
        let hostA = UUID()
        let hostB = UUID()
        let phase = LockIsolated(0)
        let enteredInFlight = AsyncStream<Void>.makeStream()
        let releaseInFlight = AsyncStream<Void>.makeStream()
        defer {
            enteredInFlight.continuation.finish()
            releaseInFlight.continuation.finish()
        }

        let store = WorkspaceRoomStore()
        store.configureTransports(
            localHost: WorkspaceRoomHostTransport { request in
                switch request.operation {
                case .list:
                    let current = phase.value
                    if current == 1 {
                        enteredInFlight.continuation.yield()
                        for await _ in releaseInFlight.stream {
                            break
                        }
                        return WorkspaceRoomsResponse(
                            hostID: hostA,
                            snapshot: WorkspaceRoomsSnapshot(revision: 2, rooms: [])
                        )
                    }
                    return WorkspaceRoomsResponse(
                        hostID: hostA,
                        snapshot: WorkspaceRoomsSnapshot(revision: current == 0 ? 1 : 3, rooms: [])
                    )
                case let .create(create):
                    let room = WorkspaceRoom(id: create.id ?? UUID(), name: create.name, revision: 4, members: [])
                    return WorkspaceRoomsResponse(
                        hostID: hostA,
                        snapshot: WorkspaceRoomsSnapshot(revision: 4, rooms: [room]),
                        room: room
                    )
                default:
                    return WorkspaceRoomsResponse(hostID: hostA, snapshot: WorkspaceRoomsSnapshot(revision: 4, rooms: []))
                }
            },
            remoteHostProvider: nil
        )
        store.configureSource(.localHost(hostID: hostA))
        #expect(store.authoritativeSnapshotRequestEpoch == 0)

        // Initial refresh establishes epoch > 0.
        _ = await store.refresh(forceFresh: true)
        #expect(store.authoritativeSnapshotRequestEpoch > 0)

        // Start a refresh BEFORE recording a freshness barrier, suspend it, record barrier, then release.
        phase.setValue(1)
        let inFlightRefresh = Task { @MainActor in
            await store.refresh(forceFresh: true)
        }
        for await _ in enteredInFlight.stream {
            break
        }
        let barrier1 = store.recordFreshnessBarrier()
        releaseInFlight.continuation.finish()
        _ = await inFlightRefresh.value
        #expect(store.snapshot.revision == 2)
        #expect(store.authoritativeSnapshotRequestEpoch < barrier1)

        // A post-barrier refresh advances authoritativeSnapshotRequestEpoch >= barrier1.
        phase.setValue(2)
        _ = await store.refresh(forceFresh: true)
        #expect(store.snapshot.revision == 3)
        #expect(store.authoritativeSnapshotRequestEpoch >= barrier1)

        // A post-barrier mutation advances authoritativeSnapshotRequestEpoch >= barrier2.
        let barrier2 = store.recordFreshnessBarrier()
        _ = try await store.createRoom(name: "Fresh")
        #expect(store.authoritativeSnapshotRequestEpoch >= barrier2)

        // A post-barrier local push advances authoritativeSnapshotRequestEpoch >= barrier3.
        let barrier3 = store.recordFreshnessBarrier()
        store.applyLocalHostSnapshot(WorkspaceRoomsSnapshot(revision: 5, rooms: []), hostID: hostA)
        #expect(store.authoritativeSnapshotRequestEpoch >= barrier3)

        // Switching sources resets authoritativeSnapshotRequestEpoch to 0 while keeping barrier monotonic.
        store.configureSource(.localHost(hostID: hostB))
        #expect(store.authoritativeSnapshotRequestEpoch == 0)
        #expect(store.recordFreshnessBarrier() > barrier3)
    }

    @Test("Concurrent cross-device move blocks stale createRoomAndAssignMember and assignMember before stealing from another Room (F02)")
    func concurrentMoveRejectsStaleExpectedSource() async throws {
        let hostA = UUID()
        let paneB = UUID()
        let roomAID = UUID()
        let roomCID = UUID()
        let agentB = AgentID(hostID: hostA, paneID: paneB)

        let snapInA = WorkspaceRoomsSnapshot(
            accountID: "acct-1",
            revision: 1,
            rooms: [
                WorkspaceRoom(
                    id: roomAID,
                    name: "Room A",
                    revision: 2,
                    members: [WorkspaceRoomMember(hostID: hostA, paneID: paneB)]
                ),
                WorkspaceRoom(id: roomCID, name: "Room C", revision: 1, members: []),
            ]
        )
        let snapInC = WorkspaceRoomsSnapshot(
            accountID: "acct-1",
            revision: 2,
            rooms: [
                WorkspaceRoom(id: roomAID, name: "Room A", revision: 3, members: []),
                WorkspaceRoom(
                    id: roomCID,
                    name: "Room C",
                    revision: 2,
                    members: [WorkspaceRoomMember(hostID: hostA, paneID: paneB)]
                ),
            ]
        )

        let snapRenamedA = WorkspaceRoomsSnapshot(
            accountID: "acct-1",
            revision: 2,
            rooms: [
                WorkspaceRoom(
                    id: roomAID,
                    name: "Room A Renamed",
                    revision: 3,
                    members: [WorkspaceRoomMember(hostID: hostA, paneID: paneB)]
                ),
                WorkspaceRoom(id: roomCID, name: "Room C", revision: 1, members: []),
            ]
        )

        let createCalls = LockIsolated(0)
        let assignRequests = LockIsolated<[AssignWorkspaceRoomMemberRequest]>([])

        func makeStore(snapshotDuringCreate: WorkspaceRoomsSnapshot? = nil) async -> WorkspaceRoomStore {
            let store = WorkspaceRoomStore()
            store.configureTransports(
                localHost: WorkspaceRoomHostTransport { request in
                    switch request.operation {
                    case .list:
                        return WorkspaceRoomsResponse(hostID: hostA, snapshot: snapInA)
                    case let .create(req):
                        createCalls.withValue { $0 += 1 }
                        let created = WorkspaceRoom(id: req.id ?? UUID(), name: req.name, revision: 1, members: [])
                        let base = snapshotDuringCreate ?? snapInA
                        let next = WorkspaceRoomsSnapshot(
                            accountID: base.accountID,
                            revision: base.revision + 1,
                            rooms: base.rooms + [created]
                        )
                        return WorkspaceRoomsResponse(hostID: hostA, snapshot: next, room: created)
                    case let .assignMember(req):
                        assignRequests.withValue { $0.append(req) }
                        return WorkspaceRoomsResponse(hostID: hostA, snapshot: snapInA)
                    default:
                        return WorkspaceRoomsResponse(hostID: hostA, snapshot: snapInA)
                    }
                },
                remoteHostProvider: nil
            )
            store.configureSource(.localHost(hostID: hostA))
            _ = await store.refresh(forceFresh: true)
            return store
        }

        // 1. Concurrent move to Room C arrives BEFORE user confirms New Room -> rejected without creating orphan Room.
        let storeBeforeCreate = await makeStore()
        let capturedInA = storeBeforeCreate.captureExpectedSource(for: agentB)
        #expect(capturedInA == .init(roomID: roomAID, revision: 2))
        storeBeforeCreate.applyLocalHostSnapshot(snapInC, hostID: hostA)
        await #expect(throws: WorkspaceRoomError.self) {
            _ = try await storeBeforeCreate.createRoomAndAssignMember(
                name: "Orphan",
                hostID: hostA,
                paneID: paneB,
                expectedSource: capturedInA
            )
        }
        #expect(createCalls.value == 0)
        #expect(assignRequests.value.isEmpty)

        // Direct assignMember with stale captured source is also rejected.
        await #expect(throws: WorkspaceRoomError.self) {
            try await storeBeforeCreate.assignMember(
                hostID: hostA,
                paneID: paneB,
                to: nil,
                expectedSource: capturedInA
            )
        }
        #expect(assignRequests.value.isEmpty)

        // 2. Concurrent move to Room C happens WHILE createRoom is in flight -> assignMember is blocked locally
        // and the error explicitly tells the user that Room D was already created AND preserves the move reason (F02).
        let storeDuringCreate = await makeStore(snapshotDuringCreate: snapInC)
        do {
            _ = try await storeDuringCreate.createRoomAndAssignMember(
                name: "Room D",
                hostID: hostA,
                paneID: paneB,
                expectedSource: capturedInA
            )
            Issue.record("Expected conflict error after concurrent move during createRoom")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .conflict)
            #expect(error.message.contains("Created “Room D”"))
            #expect(error.message.contains("moved to another Room"))
        }
        #expect(createCalls.value == 1)
        #expect(assignRequests.value.isEmpty)

        // 2b. Concurrent rename/pin on Room A during createRoom preserves the Room-changed reason
        // instead of falsely claiming the Agent was moved to another Room (F02).
        let storeRenamedDuringCreate = await makeStore(snapshotDuringCreate: snapRenamedA)
        do {
            _ = try await storeRenamedDuringCreate.createRoomAndAssignMember(
                name: "Room D2",
                hostID: hostA,
                paneID: paneB,
                expectedSource: capturedInA
            )
            Issue.record("Expected conflict error after concurrent Room rename during createRoom")
        } catch let error as WorkspaceRoomError {
            #expect(error.code == .conflict)
            #expect(error.message.contains("Created “Room D2”"))
            #expect(error.message.contains("Room changed on another device"))
            #expect(!error.message.contains("moved to another Room"))
        }
        #expect(createCalls.value == 2)
        #expect(assignRequests.value.isEmpty)

        // 3. Normal path when Agent B stays in Room A succeeds with captured expectedSourceRoomID & revision.
        let storeHappy = await makeStore()
        let created = try await storeHappy.createRoomAndAssignMember(
            name: "Room E",
            hostID: hostA,
            paneID: paneB,
            expectedSource: capturedInA
        )
        #expect(created.name == "Room E")
        #expect(assignRequests.value.count == 1)
        #expect(assignRequests.value.first?.expectedSourceRoomID == roomAID)
        #expect(assignRequests.value.first?.expectedSourceRevision == 2)
        #expect(assignRequests.value.first?.hasExpectedSourceRoom == true)
    }
}

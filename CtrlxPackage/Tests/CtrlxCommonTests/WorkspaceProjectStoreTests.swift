import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon

@Suite("WorkspaceProjectStore & Source Resolution")
@MainActor
struct WorkspaceProjectStoreTests {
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
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out waiting for async project store condition.")
    }

    @Test("Offline read-only cache displays projects while blocking mutations and fresh workflow verification")
    func offlineReadOnlyCache() async throws {
        let cacheDir = tempCacheDir()
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let projectID = UUID()
        let hostA = UUID()
        let paneA = UUID()
        let initialSnapshot = WorkspaceProjectsSnapshot(
            accountID: "acct-1",
            revision: 3,
            projects: [
                WorkspaceProject(
                    id: projectID,
                    name: "Payments",
                    revision: 1,
                    members: [WorkspaceProjectMember(hostID: hostA, paneID: paneA)]
                ),
            ]
        )
        let auth = RelayProjectsAuthContext(server: "https://relay.example.com")
        let source = WorkspaceProjectSource.relayAccount(accountID: "acct-1", auth: auth)

        // First launch online populates cache
        await withDependencies {
            $0[RelayProjectsClient.self] = RelayProjectsClient(
                list: { _ in initialSnapshot },
                create: { _, _ in WorkspaceProjectsResponse(snapshot: initialSnapshot) },
                update: { _, _, _ in WorkspaceProjectsResponse(snapshot: initialSnapshot) },
                delete: { _, _, _ in WorkspaceProjectsResponse(snapshot: initialSnapshot) },
                assignMember: { _, _ in WorkspaceProjectsResponse(snapshot: initialSnapshot) },
                reorder: { _, _ in WorkspaceProjectsResponse(snapshot: initialSnapshot) }
            )
        } operation: {
            let store = WorkspaceProjectStore(cacheDirectory: cacheDir)
            store.configureSource(source)
            let loaded = await store.refresh()
            #expect(loaded?.projects.map(\.name) == ["Payments"])
            #expect(store.isAuthoritativeOnline)
            #expect(store.canMutate)
        }

        // Second launch offline reads cache but marks read-only and blocks mutations + fresh verification
        await withDependencies {
            $0[RelayProjectsClient.self] = RelayProjectsClient(
                list: { _ in throw WorkspaceProjectError(code: .offline, message: "No network") },
                create: { _, _ in throw WorkspaceProjectError(code: .offline, message: "No network") },
                update: { _, _, _ in throw WorkspaceProjectError(code: .offline, message: "No network") },
                delete: { _, _, _ in throw WorkspaceProjectError(code: .offline, message: "No network") },
                assignMember: { _, _ in throw WorkspaceProjectError(code: .offline, message: "No network") },
                reorder: { _, _ in throw WorkspaceProjectError(code: .offline, message: "No network") }
            )
        } operation: {
            let store = WorkspaceProjectStore(cacheDirectory: cacheDir)
            store.configureSource(source)
            #expect(store.projects.map(\.name) == ["Payments"])
            #expect(store.isReadOnlyCache)
            #expect(!store.canMutate)

            await #expect(throws: WorkspaceProjectError.self) {
                _ = try await store.createProject(name: "Blocked")
            }
            await #expect(throws: WorkspaceProjectError.self) {
                _ = try await store.verifyFreshMembership(
                    projectID: projectID,
                    requiredAgents: [AgentID(hostID: hostA, paneID: paneA)]
                )
            }
        }
    }

    @Test("Switching account drops late responses from the previous account via generation fencing")
    func accountSwitchFencesLateResponses() async throws {
        let authA = RelayProjectsAuthContext(server: "https://relay.example.com")
        let sourceA = WorkspaceProjectSource.relayAccount(accountID: "acct-A", auth: authA)
        let sourceB = WorkspaceProjectSource.relayAccount(accountID: "acct-B", auth: authA)

        let snapA = WorkspaceProjectsSnapshot(
            accountID: "acct-A",
            revision: 5,
            projects: [WorkspaceProject(name: "Secret A")]
        )
        let snapB = WorkspaceProjectsSnapshot(
            accountID: "acct-B",
            revision: 1,
            projects: [WorkspaceProject(name: "Clean B")]
        )

        let releaseA = AsyncStream<Void>.makeStream()
        defer { releaseA.continuation.finish() }
        let startedA = LockIsolated(false)
        let callCount = LockIsolated(0)

        try await withDependencies {
            $0[RelayProjectsClient.self] = RelayProjectsClient(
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
                create: { _, _ in WorkspaceProjectsResponse(snapshot: snapB) },
                update: { _, _, _ in WorkspaceProjectsResponse(snapshot: snapB) },
                delete: { _, _, _ in WorkspaceProjectsResponse(snapshot: snapB) },
                assignMember: { _, _ in WorkspaceProjectsResponse(snapshot: snapB) },
                reorder: { _, _ in WorkspaceProjectsResponse(snapshot: snapB) }
            )
        } operation: {
            let store = WorkspaceProjectStore()
            store.configureSource(sourceA)
            let refreshA = Task { await store.refresh() }

            try await waitUntil { startedA.value }
            // Switch to account B before account A's refresh returns
            store.configureSource(sourceB)
            let loadedB = await store.refresh()
            #expect(loadedB?.projects.map(\.name) == ["Clean B"])

            // Release late response from account A — must be ignored
            releaseA.continuation.yield()
            releaseA.continuation.finish()
            let droppedA = await refreshA.value
            #expect(droppedA == nil)
            #expect(store.projects.map(\.name) == ["Clean B"])
            #expect(store.snapshot.accountID == "acct-B")
        }
    }

    @Test("PendingProjectAgentBind records failed post-create bind and clears after retry succeeds")
    func pendingBindRetryClearsEntry() async throws {
        let projectID = UUID()
        let hostID = UUID()
        let paneID = UUID()
        let initial = WorkspaceProjectsSnapshot(
            revision: 1,
            projects: [WorkspaceProject(id: projectID, name: "Infra", revision: 1)]
        )
        let afterAssign = WorkspaceProjectsSnapshot(
            revision: 2,
            projects: [
                WorkspaceProject(
                    id: projectID,
                    name: "Infra",
                    revision: 2,
                    members: [WorkspaceProjectMember(hostID: hostID, paneID: paneID)]
                ),
            ]
        )

        let transport = WorkspaceProjectHostTransport { request in
            switch request.operation {
            case .list:
                WorkspaceProjectsResponse(hostID: hostID, snapshot: initial)
            case .assignMember:
                WorkspaceProjectsResponse(hostID: hostID, snapshot: afterAssign, project: afterAssign.projects.first)
            default:
                WorkspaceProjectsResponse(hostID: hostID, snapshot: initial)
            }
        }
        let store = WorkspaceProjectStore(localHostTransport: transport)
        store.configureSource(.localHost(hostID: hostID))
        _ = await store.refresh()

        store.recordPendingBind(
            projectID: projectID,
            projectName: "Infra",
            hostID: hostID,
            paneID: paneID,
            agentDisplayName: "codex-1",
            error: WorkspaceProjectError(code: .offline, message: "Temporary disconnect")
        )
        #expect(store.pendingBinds.count == 1)
        let pendingID = try #require(store.pendingBinds.first?.id)

        try await store.retryPendingBind(id: pendingID)
        #expect(store.pendingBinds.isEmpty)
        #expect(store.project(containing: AgentID(hostID: hostID, paneID: paneID))?.id == projectID)
    }

    @Test("WorkspaceProjectSourceResolver selects metered Relay, self-hosted Primary Host, or local Host cleanly")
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
        let metered = await WorkspaceProjectSourceResolver.resolve(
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
        let primaryRemote = await WorkspaceProjectSourceResolver.resolve(
            serverURL: "https://selfhosted.local",
            credentialProbes: [.init()],
            preferredPrimaryPairID: "pair-mac-mini",
            remoteHosts: [
                .init(
                    pairID: "pair-mac-mini",
                    hostID: remoteHostID,
                    hostName: "Mac mini",
                    isConnected: true,
                    supportsWorkspaceProjects: true
                ),
            ],
            localHostID: localHostID,
            previousSource: .unconfigured,
            accessClient: openClient
        )
        #expect(primaryRemote == .primaryRemoteHost(pairID: "pair-mac-mini", hostID: remoteHostID, hostName: "Mac mini"))

        let localFallback = await WorkspaceProjectSourceResolver.resolve(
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
    func offlineColdStartPreservesReadOnlySource() async throws {
        let cacheDir = tempCacheDir()
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let localHostID = UUID()
        let projectID = UUID()
        let auth = RelayProjectsAuthContext(server: "https://relay.ctrlx.io")
        let source = WorkspaceProjectSource.relayAccount(accountID: "acct-cold", auth: auth)
        let snap = WorkspaceProjectsSnapshot(
            accountID: "acct-cold",
            revision: 4,
            projects: [WorkspaceProject(id: projectID, name: "Cached Cloud Project", revision: 2)]
        )

        // Session 1 (online): populates both snapshot cache and `last-source.json`
        await withDependencies {
            $0[RelayProjectsClient.self] = RelayProjectsClient(
                list: { _ in snap },
                create: { _, _ in WorkspaceProjectsResponse(snapshot: snap) },
                update: { _, _, _ in WorkspaceProjectsResponse(snapshot: snap) },
                delete: { _, _, _ in WorkspaceProjectsResponse(snapshot: snap) },
                assignMember: { _, _ in WorkspaceProjectsResponse(snapshot: snap) },
                reorder: { _, _ in WorkspaceProjectsResponse(snapshot: snap) }
            )
        } operation: {
            let store = WorkspaceProjectStore(cacheDirectory: cacheDir)
            store.configureSource(
                source,
                hostScope: WorkspaceProjectHostScope(allowsLocalHost: true, allowedRemotePairIDs: ["pair-a"])
            )
            let loaded = await store.refresh()
            #expect(loaded?.projects.map(\.name) == ["Cached Cloud Project"])
        }

        // Session 2 (cold start while completely offline): must restore `.relayAccount` read-only cache,
        // NOT fall through to writable `.localHost`!
        let offlineAccess = RelayAccessClient(
            status: { _, _, _ in throw URLError(.notConnectedToInternet) },
            removePair: { _, _, _ in },
            validateKey: { _, _ in throw URLError(.notConnectedToInternet) }
        )
        let coldStore = WorkspaceProjectStore(cacheDirectory: cacheDir)
        #expect(coldStore.source == source)
        #expect(coldStore.isReadOnlyCache)
        #expect(!coldStore.canMutate)
        #expect(coldStore.projects.map(\.name) == ["Cached Cloud Project"])
        #expect(coldStore.allowsRemoteHost(pairID: "pair-a"))
        #expect(!coldStore.allowsRemoteHost(pairID: "pair-other-account"))

        let resolved = await WorkspaceProjectSourceResolver.resolveWithScope(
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
    func multiAccountHostIsolation() async throws {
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

        let resolution = await WorkspaceProjectSourceResolver.resolveWithScope(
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
            $0[RelayProjectsClient.self] = RelayProjectsClient(
                list: { _ in
                    listCalls.withValue { $0 += 1 }
                    return WorkspaceProjectsSnapshot(accountID: "acct-X", revision: 2)
                },
                create: { _, _ in WorkspaceProjectsResponse(snapshot: WorkspaceProjectsSnapshot(accountID: "acct-X", revision: 2)) },
                update: { _, _, _ in WorkspaceProjectsResponse(snapshot: WorkspaceProjectsSnapshot(accountID: "acct-X", revision: 2)) },
                delete: { _, _, _ in WorkspaceProjectsResponse(snapshot: WorkspaceProjectsSnapshot(accountID: "acct-X", revision: 2)) },
                assignMember: { _, _ in WorkspaceProjectsResponse(snapshot: WorkspaceProjectsSnapshot(accountID: "acct-X", revision: 2)) },
                reorder: { _, _ in WorkspaceProjectsResponse(snapshot: WorkspaceProjectsSnapshot(accountID: "acct-X", revision: 2)) }
            )
        } operation: {
            let store = WorkspaceProjectStore()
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
        let auth = RelayProjectsAuthContext(server: "https://relay.ctrlx.io")
        let source = WorkspaceProjectSource.relayAccount(accountID: "acct-mono", auth: auth)

        let snap10 = WorkspaceProjectsSnapshot(
            accountID: "acct-mono",
            revision: 10,
            projects: [WorkspaceProject(id: projectID, name: "Mono", revision: 1, members: [])]
        )
        let snap11 = WorkspaceProjectsSnapshot(
            accountID: "acct-mono",
            revision: 11,
            projects: [
                WorkspaceProject(
                    id: projectID,
                    name: "Mono",
                    revision: 2,
                    members: [WorkspaceProjectMember(hostID: hostID, paneID: paneID)]
                ),
            ]
        )

        let refreshStarted = LockIsolated(false)
        let releaseStaleRefresh = AsyncStream<Void>.makeStream()
        defer { releaseStaleRefresh.continuation.finish() }
        let listCount = LockIsolated(0)

        try await withDependencies {
            $0[RelayProjectsClient.self] = RelayProjectsClient(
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
                create: { _, _ in WorkspaceProjectsResponse(snapshot: snap11) },
                update: { _, _, _ in WorkspaceProjectsResponse(snapshot: snap11) },
                delete: { _, _, _ in WorkspaceProjectsResponse(snapshot: snap11) },
                assignMember: { _, _ in WorkspaceProjectsResponse(snapshot: snap11, project: snap11.projects.first) },
                reorder: { _, _ in WorkspaceProjectsResponse(snapshot: snap11) }
            )
        } operation: {
            let store = WorkspaceProjectStore()
            store.configureSource(source)
            _ = await store.refresh()
            #expect(store.snapshot.revision == 10)

            // Start slow refresh (will resolve with stale rev 10)
            let staleTask = Task { await store.refresh() }
            try await waitUntil { refreshStarted.value }

            // Commit newer mutation (rev 11) while refresh is still in flight
            try await store.assignMember(hostID: hostID, paneID: paneID, to: projectID)
            #expect(store.snapshot.revision == 11)
            #expect(store.project(containing: AgentID(hostID: hostID, paneID: paneID))?.id == projectID)

            // Release stale rev 10 refresh -> store MUST retain rev 11!
            releaseStaleRefresh.continuation.yield()
            releaseStaleRefresh.continuation.finish()
            let returned = await staleTask.value
            #expect(returned?.revision == 11)
            #expect(store.snapshot.revision == 11)
            #expect(store.project(containing: AgentID(hostID: hostID, paneID: paneID))?.id == projectID)
        }
    }

    @Test("Single revision hint arriving mid-flight triggers a bounded follow-up refresh (#13)")
    func revisionHintDuringInFlightRefreshTriggersFollowUp() async throws {
        let projectID = UUID()
        let hostID = UUID()
        let paneID = UUID()
        let auth = RelayProjectsAuthContext(server: "https://relay.ctrlx.io")
        let source = WorkspaceProjectSource.relayAccount(accountID: "acct-hint", auth: auth)

        let snap10 = WorkspaceProjectsSnapshot(
            accountID: "acct-hint",
            revision: 10,
            projects: [WorkspaceProject(id: projectID, name: "Hinted", revision: 1, members: [])]
        )
        let snap11 = WorkspaceProjectsSnapshot(
            accountID: "acct-hint",
            revision: 11,
            projects: [
                WorkspaceProject(
                    id: projectID,
                    name: "Hinted",
                    revision: 2,
                    members: [WorkspaceProjectMember(hostID: hostID, paneID: paneID)]
                ),
            ]
        )

        let secondRefreshEntered = LockIsolated(false)
        let releaseSecondRefresh = AsyncStream<Void>.makeStream()
        defer { releaseSecondRefresh.continuation.finish() }
        let listCount = LockIsolated(0)

        try await withDependencies {
            $0[RelayProjectsClient.self] = RelayProjectsClient(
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
                create: { _, _ in WorkspaceProjectsResponse(snapshot: snap11) },
                update: { _, _, _ in WorkspaceProjectsResponse(snapshot: snap11) },
                delete: { _, _, _ in WorkspaceProjectsResponse(snapshot: snap11) },
                assignMember: { _, _ in WorkspaceProjectsResponse(snapshot: snap11) },
                reorder: { _, _ in WorkspaceProjectsResponse(snapshot: snap11) }
            )
        } operation: {
            let store = WorkspaceProjectStore()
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
            #expect(store.project(containing: AgentID(hostID: hostID, paneID: paneID))?.id == projectID)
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
        let snapX = WorkspaceProjectsSnapshot(accountID: "acct-X", revision: 1)

        try await withDependencies {
            $0[RelayProjectsClient.self] = RelayProjectsClient(
                list: { _ in snapX },
                create: { _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                update: { _, _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                delete: { _, _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                assignMember: { _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                reorder: { _, _ in WorkspaceProjectsResponse(snapshot: snapX) }
            )
        } operation: {
            let store = WorkspaceProjectStore()
            let probes: [WorkspaceProjectSourceResolver.CredentialProbe] = [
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
    func partialAccountProbeTimeoutPreservesActiveAccountWithoutSilentSwitch() async throws {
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
        let snapX = WorkspaceProjectsSnapshot(
            accountID: "acct-X",
            revision: 3,
            projects: [WorkspaceProject(name: "X Project")]
        )
        let snapY = WorkspaceProjectsSnapshot(
            accountID: "acct-Y",
            revision: 1,
            projects: [WorkspaceProject(name: "Y Project")]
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

        let probes: [WorkspaceProjectSourceResolver.CredentialProbe] = [
            .init(),
            .init(pairID: "pair-X", role: "viewer"),
            .init(pairID: "pair-Y", role: "viewer"),
            .init(pairID: "pair-Z", role: "viewer"),
        ]

        await withDependencies {
            $0[RelayProjectsClient.self] = RelayProjectsClient(
                list: { auth in
                    if auth.pairID == "pair-Y" {
                        return snapY
                    }
                    if xMode.value == .transientTimeout {
                        throw WorkspaceProjectError(code: .offline, message: "Timed out")
                    }
                    return snapX
                },
                create: { _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                update: { _, _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                delete: { _, _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                assignMember: { _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                reorder: { _, _ in WorkspaceProjectsResponse(snapshot: snapX) }
            )
        } operation: {
            let store = WorkspaceProjectStore()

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
            #expect(store.projects.map(\.name) == ["X Project"])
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
            #expect(store.projects.map(\.name) == ["X Project"])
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
            #expect(store.projects.map(\.name) == ["Y Project"])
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
        let snapX = WorkspaceProjectsSnapshot(
            accountID: "acct-X",
            revision: 2,
            projects: [WorkspaceProject(name: "X Project")]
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
        let baseProbes: [WorkspaceProjectSourceResolver.CredentialProbe] = [
            .init(),
            .init(pairID: "pair-X", role: "viewer"),
        ]

        await withDependencies {
            $0[RelayProjectsClient.self] = RelayProjectsClient(
                list: { _ in
                    if listUnauthorized.value {
                        throw WorkspaceProjectError(code: .unauthorized, message: "401 Unauthorized")
                    }
                    if mode.value == .offlineTimeout {
                        throw WorkspaceProjectError(code: .offline, message: "Offline")
                    }
                    if mode.value == .loggedOut {
                        throw WorkspaceProjectError(code: .unauthorized, message: "Signed out")
                    }
                    return snapX
                },
                create: { _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                update: { _, _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                delete: { _, _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                assignMember: { _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                reorder: { _, _ in WorkspaceProjectsResponse(snapshot: snapX) }
            )
        } operation: {
            let store = WorkspaceProjectStore(cacheDirectory: cacheDir)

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
            #expect(store.projects.map(\.name) == ["X Project"])

            let warmRestore = WorkspaceProjectStore(cacheDirectory: cacheDir)
            #expect(warmRestore.source.accountID == "acct-X")
            #expect(warmRestore.projects.map(\.name) == ["X Project"])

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
            #expect(store.projects.map(\.name) == ["X Project"])

            // 3. Direct refresh hitting 401/403 on `.relayAccount` transitions to `.unconfigured`,
            // clears visible snapshot and persisted source, and never leaves `isLoading` stranded.
            listUnauthorized.setValue(true)
            _ = await store.refresh(forceFresh: true)
            #expect(store.source == .unconfigured)
            #expect(store.projects.isEmpty)
            #expect(!store.isAuthoritativeOnline)
            #expect(!store.isLoading)
            let afterDirectUnauthorized = WorkspaceProjectStore(cacheDirectory: cacheDir)
            #expect(afterDirectUnauthorized.source == .unconfigured)
            #expect(afterDirectUnauthorized.projects.isEmpty)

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
            #expect(store.projects.map(\.name) == ["X Project"])

            let reauthedColdRestart = WorkspaceProjectStore(cacheDirectory: cacheDir)
            #expect(reauthedColdRestart.source.accountID == "acct-X")
            #expect(reauthedColdRestart.isReadOnlyCache)
            #expect(reauthedColdRestart.projects.map(\.name) == ["X Project"])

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
            #expect(reauthedColdRestart.projects.map(\.name) == ["X Project"])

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
            #expect(store.projects.isEmpty)
            #expect(!store.isAuthoritativeOnline)

            // Cold restart MUST NOT resurrect signed-out account X or cached Projects.
            let coldRestart = WorkspaceProjectStore(cacheDirectory: cacheDir)
            #expect(coldRestart.source == .unconfigured)
            #expect(coldRestart.projects.isEmpty)
        }
    }

    @Test("Unauthorized mutations clear cache/source, and in-flight refresh/verify/mutate/resolve cannot resurrect 401-cleared account (#12)")
    func unauthorizedMutationsAndInterleavedInFlightResponsesCannotResurrectSignedOutAccount() async throws {
        let cacheDir = tempCacheDir()
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let localHostID = UUID()
        let paneA = UUID()
        let projectID = UUID()
        let memberA = WorkspaceProjectMember(hostID: localHostID, paneID: paneA)
        let projectX = WorkspaceProject(id: projectID, name: "X Project", revision: 1, members: [memberA])
        let snapX = WorkspaceProjectsSnapshot(accountID: "acct-X", revision: 2, projects: [projectX])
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

        let probes: [WorkspaceProjectSourceResolver.CredentialProbe] = [
            .init(),
            .init(pairID: "pair-X", role: "viewer"),
        ]

        try await withDependencies {
            $0[RelayProjectsClient.self] = RelayProjectsClient(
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
                        throw WorkspaceProjectError(code: .unauthorized, message: "401 Unauthorized")
                    }
                    return snapX
                },
                create: { _, _ in WorkspaceProjectsResponse(snapshot: snapX, project: projectX) },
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
                        return WorkspaceProjectsResponse(snapshot: snapX, project: projectX)
                    }
                    if failUpdateUnauthorized.value {
                        throw WorkspaceProjectError(code: .unauthorized, message: "401 Unauthorized")
                    }
                    return WorkspaceProjectsResponse(snapshot: snapX, project: projectX)
                },
                delete: { _, _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                assignMember: { _, _ in
                    if failAssignUnauthorized.value {
                        throw WorkspaceProjectError(code: .unauthorized, message: "401 Unauthorized")
                    }
                    return WorkspaceProjectsResponse(snapshot: snapX, project: projectX)
                },
                reorder: { _, _ in WorkspaceProjectsResponse(snapshot: snapX) }
            )
        } operation: {
            let store = WorkspaceProjectStore(cacheDirectory: cacheDir)

            // 1. Online sign-in, then `updateProject` receives 401 -> clears snapshot, `.unconfigured`, no cold-start restore.
            _ = await store.resolveAndConfigure(
                serverURL: "https://relay.ctrlx.io",
                credentialProbes: probes,
                preferredPrimaryPairID: nil,
                remoteHosts: [],
                localHostID: localHostID,
                accessClient: accessClient
            )
            #expect(store.projects.map(\.name) == ["X Project"])
            #expect(store.canMutate)

            failUpdateUnauthorized.setValue(true)
            await #expect(throws: WorkspaceProjectError.self) {
                _ = try await store.updateProject(id: projectID, name: "Renamed", expectedRevision: 1)
            }
            #expect(store.source == .unconfigured)
            #expect(store.projects.isEmpty)
            #expect(!store.canMutate)
            let afterUpdate401 = WorkspaceProjectStore(cacheDirectory: cacheDir)
            #expect(afterUpdate401.source == .unconfigured)
            #expect(afterUpdate401.projects.isEmpty)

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
            #expect(store.projects.map(\.name) == ["X Project"])
            let afterReauth = WorkspaceProjectStore(cacheDirectory: cacheDir)
            #expect(afterReauth.source.accountID == "acct-X")
            #expect(afterReauth.projects.map(\.name) == ["X Project"])

            failAssignUnauthorized.setValue(true)
            await #expect(throws: WorkspaceProjectError.self) {
                try await store.assignMember(hostID: localHostID, paneID: paneA, to: nil)
            }
            #expect(store.source == .unconfigured)
            #expect(store.projects.isEmpty)
            #expect(!store.canMutate)
            let afterAssign401 = WorkspaceProjectStore(cacheDirectory: cacheDir)
            #expect(afterAssign401.source == .unconfigured)
            #expect(afterAssign401.projects.isEmpty)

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
            #expect(store.projects.map(\.name) == ["X Project"])

            suspendNextList.setValue(true)
            let staleVerifyTask = Task {
                try await store.verifyFreshMembership(projectID: projectID, requiredAgents: [memberA.agentID])
            }
            try await waitUntil { listSuspended.value }

            suspendNextUpdate.setValue(true)
            let staleMutateTask = Task {
                try await store.updateProject(id: projectID, name: "Stale Write", expectedRevision: 1)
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
            #expect(store.projects.isEmpty)
            #expect(!store.canMutate)
            #expect(!store.isLoading)

            // Release all three pre-401 in-flight operations -> every single one MUST be fenced and leave store cleared!
            releaseList.continuation.yield()
            releaseList.continuation.finish()
            releaseUpdate.continuation.yield()
            releaseUpdate.continuation.finish()
            releaseStatus.continuation.yield()
            releaseStatus.continuation.finish()

            await #expect(throws: WorkspaceProjectError.self) {
                _ = try await staleVerifyTask.value
            }
            await #expect(throws: WorkspaceProjectError.self) {
                _ = try await staleMutateTask.value
            }
            let staleResolveResult = await staleResolveTask.value
            #expect(staleResolveResult == nil)

            #expect(store.source == .unconfigured)
            #expect(store.projects.isEmpty)
            #expect(!store.canMutate)
            #expect(!store.isAuthoritativeOnline)
            #expect(!store.isLoading)
            let finalColdRestart = WorkspaceProjectStore(cacheDirectory: cacheDir)
            #expect(finalColdRestart.source == .unconfigured)
            #expect(finalColdRestart.projects.isEmpty)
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
        let snapX = WorkspaceProjectsSnapshot(
            accountID: "acct-X",
            revision: 2,
            projects: [WorkspaceProject(name: "X Project")]
        )
        let snapY = WorkspaceProjectsSnapshot(
            accountID: "acct-Y",
            revision: 1,
            projects: [WorkspaceProject(name: "Y Project")]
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
            $0[RelayProjectsClient.self] = RelayProjectsClient(
                list: { auth in
                    lastObservedExpectedHeader.setValue(auth.expectedAccountID)
                    if listOffline.value {
                        throw WorkspaceProjectError(code: .offline, message: "Offline")
                    }
                    guard let key = storedKey.value, !revokedKeys.value.contains(key), let acct = accountForKey(key) else {
                        throw WorkspaceProjectError(code: .unauthorized, message: "401 Unauthorized")
                    }
                    if let expected = auth.expectedAccountID, expected != acct {
                        throw WorkspaceProjectError(code: .unauthorized, message: "Relay credential belongs to a different account.")
                    }
                    return acct == "acct-X" ? snapX : snapY
                },
                create: { request, auth in
                    lastObservedExpectedHeader.setValue(auth.expectedAccountID)
                    guard let key = storedKey.value, !revokedKeys.value.contains(key), let acct = accountForKey(key) else {
                        throw WorkspaceProjectError(code: .unauthorized, message: "401 Unauthorized")
                    }
                    if let expected = auth.expectedAccountID, expected != acct {
                        throw WorkspaceProjectError(code: .unauthorized, message: "Relay credential belongs to a different account.")
                    }
                    createdByAccount.withValue { $0[acct, default: []].append(request.name) }
                    let created = WorkspaceProject(name: request.name)
                    let base = acct == "acct-X" ? snapX : snapY
                    let updated = WorkspaceProjectsSnapshot(accountID: acct, revision: base.revision + 1, projects: base.projects + [created])
                    return WorkspaceProjectsResponse(snapshot: updated, project: created)
                },
                update: { _, _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                delete: { _, _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                assignMember: { _, _ in WorkspaceProjectsResponse(snapshot: snapX) },
                reorder: { _, _ in WorkspaceProjectsResponse(snapshot: snapX) }
            )
        } operation: {
            let liveLocalTransport = WorkspaceProjectHostTransport { _ in
                WorkspaceProjectsResponse(hostID: localHostID, snapshot: WorkspaceProjectsSnapshot())
            }
            let store = WorkspaceProjectStore(cacheDirectory: cacheDir, localHostTransport: liveLocalTransport)
            let resolveStandaloneMac: @MainActor @Sendable () async -> Void = { [weak store] in
                guard let store else { return }
                var probes: [WorkspaceProjectSourceResolver.CredentialProbe] = [.init()]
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
            #expect(store.projects.map(\.name) == ["X Project"])
            #expect(store.canMutate)
            #expect(lastObservedExpectedHeader.value == "acct-X")

            // 2. Credential expires -> 401 moves store to `.unconfigured`.
            revokedKeys.setValue(["key-X"])
            _ = await store.refresh(forceFresh: true)
            #expect(store.source == .unconfigured)
            #expect(store.projects.isEmpty)
            #expect(!store.canMutate)

            // 3. Once key-X is re-activated, clicking sidebar Refresh (`store.refresh()`) while `.unconfigured`
            // re-resolves via `sourceResolver` WITHOUT needing restart or paired remote Hosts (#12-3).
            revokedKeys.setValue([])
            let recoveredByRefresh = await store.refresh()
            #expect(recoveredByRefresh?.projects.map(\.name) == ["X Project"])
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
            #expect(store.projects.map(\.name) == ["X Project"])
            #expect(store.canMutate)
            let coldAfterSettingsSave = WorkspaceProjectStore(cacheDirectory: cacheDir)
            #expect(coldAfterSettingsSave.source.accountID == "acct-X")
            #expect(coldAfterSettingsSave.projects.map(\.name) == ["X Project"])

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
            #expect(store.projects.map(\.name) == ["X Project"])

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
            await #expect(throws: WorkspaceProjectError.self) {
                _ = try await store.createProject(name: "Mid-Switch Blocked")
            }
            #expect(createdByAccount.value.isEmpty)

            releaseCredentialSave.continuation.yield()
            releaseCredentialSave.continuation.finish()
            _ = try await switchTask.value
            #expect(store.source.accountID == "acct-Y")
            #expect(store.projects.map(\.name) == ["Y Project"])
            #expect(store.canMutate)

            // 6. Even if Keychain is swapped out-of-band (key-Y -> key-X) without UI re-resolution,
            // `createProject` sends `expectedAccountID: "acct-Y"`, rejects BEFORE writing into acct-X,
            // and clears stale acct-Y (#12-1).
            storedKey.setValue("key-X")
            await #expect(throws: WorkspaceProjectError.self) {
                _ = try await store.createProject(name: "Wrong Account Project")
            }
            #expect(lastObservedExpectedHeader.value == "acct-Y")
            #expect(createdByAccount.value["acct-X"] == nil)
            #expect(createdByAccount.value["acct-Y"] == nil)
            #expect(store.source == .unconfigured)
            #expect(store.projects.isEmpty)
            #expect(!store.canMutate)

            // 7. Preserved path: self-hosted `.localHost` source is untouched by credential change hooks.
            let localStore = WorkspaceProjectStore(localHostTransport: liveLocalTransport)
            localStore.configureSource(.localHost(hostID: localHostID))
            localStore.beginRelayCredentialChange()
            localStore.finishRelayCredentialChange(validatedAccountID: nil, serverURL: "")
            #expect(localStore.source == .localHost(hostID: localHostID))
            #expect(localStore.canMutate)
        }
    }

    @Test("Weak-capturing sourceResolver closure allows WorkspaceProjectStore to deallocate cleanly (#12-3)")
    func sourceResolverWithWeakCaptureDeallocatesStore() {
        weak var weakStore: WorkspaceProjectStore?
        do {
            let store = WorkspaceProjectStore()
            weakStore = store
            store.configureSourceResolver { [weak store] in
                _ = store?.source
            }
        }
        #expect(weakStore == nil)
    }

    @Test("RemoteProjectBindPoller reports disconnect after create, resolves delayed identity, and times out cleanly (#16)")
    func remoteProjectBindPollerDisconnectAndDelayedIdentity() async {
        let hostID = UUID()
        let paneID = UUID()

        // 1. Disconnects before identity arrives -> `.disconnected` (never silent return!)
        var connected = true
        var refreshes = 0
        let disconnected = await RemoteProjectBindPoller.poll(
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
        let ready = await RemoteProjectBindPoller.poll(
            attempts: 3,
            delay: .zero,
            isConnected: { true },
            lookup: { frame >= 1 ? (hostID: hostID, paneID: paneID, displayName: "agent-b") : nil },
            requestRefresh: { frame += 1 }
        )
        #expect(ready == .ready(hostID: hostID, paneID: paneID, displayName: "agent-b"))

        // 3. Stays connected with no identity -> `.timedOut`
        let timedOut = await RemoteProjectBindPoller.poll(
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
        let createResult = await RemoteProjectBindPoller.poll(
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
        let forkResult = await RemoteProjectBindPoller.poll(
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
}

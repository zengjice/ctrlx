#if os(macOS)
    import CtrlxLoopbackTestSupport
    @testable import CtrlxCore
    import CtrlxCommon
    import CtrlxEncryption
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerFeature

    @Suite("HostDirectoryCoordinator, local pane isolation, Room Notes protection & schema 17->18 upgrade")
    struct HostDirectoryCoordinatorTests {
        private func makeTempDir(_ prefix: String) throws -> URL {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        private func makePane(
            paneId: String,
            sessionName: String,
            windowIndex: Int = 0,
            paneIndex: Int = 0,
            currentPath: String,
            directoryPath: String? = nil,
            sessionID: UUID = UUID(),
            windowID: UUID = UUID(),
            paneUUID: UUID = UUID()
        ) -> PaneInfo {
            PaneInfo(
                paneId: paneId,
                target: "\(sessionName):\(windowIndex).\(paneIndex)",
                sessionName: sessionName,
                windowIndex: windowIndex,
                paneIndex: paneIndex,
                command: "codex",
                currentPath: currentPath,
                width: 120,
                height: 40,
                isActive: paneIndex == 0,
                windowName: "agent",
                isWindowActive: true,
                directoryPath: directoryPath,
                workspaceIdentity: WorkspacePaneIdentity(
                    serverID: "srv-local",
                    sessionID: sessionID,
                    windowID: windowID,
                    paneID: paneUUID
                )
            )
        }

        @Test("Directory canonicalizes symlinks to one Directory while keeping distinct Git worktrees independent")
        func symlinkNormalizationAndWorktreeIndependence() throws {
            let root = try makeTempDir("ctrlx-dir-canon")
            defer { try? FileManager.default.removeItem(at: root) }

            let realRepo = root.appendingPathComponent("repo-main")
            let symlinkRepo = root.appendingPathComponent("repo-link")
            let worktreeDir = root.appendingPathComponent("repo-wt-feature")
            try FileManager.default.createDirectory(at: realRepo, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: symlinkRepo, withDestinationURL: realRepo)

            // Initialize real git repo + add a separate git worktree so `.git` points back to repo-main.
            func runGit(_ args: [String], cwd: URL) throws {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                proc.arguments = args
                proc.currentDirectoryURL = cwd
                proc.standardOutput = Pipe()
                proc.standardError = Pipe()
                try proc.run()
                proc.waitUntilExit()
                #expect(proc.terminationStatus == 0)
            }
            try runGit(["init", "-q"], cwd: realRepo)
            try runGit(["config", "user.email", "test@ctrlx.local"], cwd: realRepo)
            try runGit(["config", "user.name", "CtrlX Test"], cwd: realRepo)
            try Data("hello\n".utf8).write(to: realRepo.appendingPathComponent("README.md"))
            try runGit(["add", "README.md"], cwd: realRepo)
            try runGit(["commit", "-q", "-m", "init"], cwd: realRepo)
            try runGit(["worktree", "add", "-q", "-b", "feature", worktreeDir.path], cwd: realRepo)

            let canonMain = HostDirectoryPath.canonicalize(realRepo.path)
            let canonLink = HostDirectoryPath.canonicalize(symlinkRepo.path)
            let canonWorktree = HostDirectoryPath.canonicalize(worktreeDir.path)

            // Symlink normalizes to the exact same canonical Directory as the real path.
            #expect(canonMain == canonLink)
            // Distinct Git worktree MUST remain an independent Directory (not collapsed via `.git` common dir).
            #expect(canonMain != canonWorktree)

            // Session anchored to realRepo matches symlinkRepo lookup, but does NOT match worktreeDir.
            let mainPane = makePane(
                paneId: "%1",
                sessionName: "repo-main",
                currentPath: realRepo.path,
                directoryPath: canonMain
            )
            let matchedViaLink = HostDirectoryCoordinator.matchingSingleDirectorySession(
                for: canonLink,
                panes: [mainPane]
            )
            #expect(matchedViaLink?.sessionName == "repo-main")
            #expect(matchedViaLink?.canonicalPath == canonMain)

            let matchedViaWorktree = HostDirectoryCoordinator.matchingSingleDirectorySession(
                for: canonWorktree,
                panes: [mainPane]
            )
            #expect(matchedViaWorktree == nil)
        }

        @Test("Pre-upgrade legacy multi-directory sessions stay untouched while legacy single-directory sessions reuse cleanly")
        func legacyMultiDirectorySessionUntouched() throws {
            let root = try makeTempDir("ctrlx-dir-legacy")
            defer { try? FileManager.default.removeItem(at: root) }

            let dirA = root.appendingPathComponent("service-a")
            let dirB = root.appendingPathComponent("service-b")
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            let canonA = HostDirectoryPath.canonicalize(dirA.path)

            // Legacy multi-directory session (no `@ctrlx-directory-path` option, panes in dirA and dirB).
            let legacyMultiPanes = [
                makePane(paneId: "%1", sessionName: "legacy-multi", windowIndex: 0, currentPath: dirA.path, directoryPath: nil),
                makePane(paneId: "%2", sessionName: "legacy-multi", windowIndex: 1, currentPath: dirB.path, directoryPath: nil),
            ]
            #expect(
                HostDirectoryCoordinator.matchingSingleDirectorySession(
                    for: canonA,
                    panes: legacyMultiPanes
                ) == nil
            )

            // Legacy single-directory session (no `@ctrlx-directory-path`, all panes in dirA) IS reused.
            let legacySinglePanes = [
                makePane(paneId: "%3", sessionName: "legacy-single", windowIndex: 0, currentPath: dirA.path, directoryPath: nil),
                makePane(paneId: "%4", sessionName: "legacy-single", windowIndex: 1, currentPath: dirA.path, directoryPath: nil),
            ]
            let matched = HostDirectoryCoordinator.matchingSingleDirectorySession(
                for: canonA,
                panes: legacySinglePanes
            )
            #expect(matched?.sessionName == "legacy-single")
        }

        @Test("HostDirectoryCoordinator serializes concurrent creates on the same canonical path so only one session is created")
        func concurrentSameDirectorySerialization() async throws {
            let root = try makeTempDir("ctrlx-dir-lock")
            defer { try? FileManager.default.removeItem(at: root) }
            let realDir = root.appendingPathComponent("app")
            let linkDir = root.appendingPathComponent("app-link")
            try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

            let coordinator = HostDirectoryCoordinator()
            let activeInCriticalSection = LockIsolated(0)
            let maxOverlap = LockIsolated(0)
            let createdCount = LockIsolated(0)

            let canon1 = HostDirectoryPath.canonicalize(realDir.path)
            let canon2 = HostDirectoryPath.canonicalize(linkDir.path)
            #expect(canon1 == canon2)

            async let first: String = coordinator.withDirectoryLock(canonicalPath: canon1) {
                let current = activeInCriticalSection.withValue {
                    $0 += 1
                    return $0
                }
                maxOverlap.withValue { $0 = max($0, current) }
                try? await Task.sleep(for: .milliseconds(40))
                if await coordinator.recentSession(for: canon1) == nil {
                    createdCount.withValue { $0 += 1 }
                    await coordinator.recordCreatedSession(.init(sessionName: "app", sessionID: nil, canonicalPath: canon1))
                }
                activeInCriticalSection.withValue { $0 -= 1 }
                return (await coordinator.recentSession(for: canon1))?.sessionName ?? ""
            }

            async let second: String = coordinator.withDirectoryLock(canonicalPath: canon2) {
                let current = activeInCriticalSection.withValue {
                    $0 += 1
                    return $0
                }
                maxOverlap.withValue { $0 = max($0, current) }
                if await coordinator.recentSession(for: canon2) == nil {
                    createdCount.withValue { $0 += 1 }
                    await coordinator.recordCreatedSession(.init(sessionName: "app-dup", sessionID: nil, canonicalPath: canon2))
                }
                activeInCriticalSection.withValue { $0 -= 1 }
                return (await coordinator.recentSession(for: canon2))?.sessionName ?? ""
            }

            let results = await (first, second)
            #expect(maxOverlap.value == 1)
            #expect(createdCount.value == 1)
            #expect(results.0 == results.1)
            #expect(["app", "app-dup"].contains(results.0))
        }

        @Test("Local same-window multi-pane isolation scopes views per pane and excludes claimed panes from fallback LocalRoom")
        func localSameWindowMultiPaneIsolation() throws {
            let hostID = UUID()
            let sessionID = UUID()
            let windowUUID = UUID()
            let pane1UUID = UUID()
            let pane2UUID = UUID()

            let pane1 = makePane(paneId: "%1", sessionName: "repo", paneIndex: 0, currentPath: "/tmp/repo", sessionID: sessionID, windowID: windowUUID, paneUUID: pane1UUID)
            let pane2 = makePane(paneId: "%2", sessionName: "repo", paneIndex: 1, currentPath: "/tmp/repo", sessionID: sessionID, windowID: windowUUID, paneUUID: pane2UUID)
            let window = LocalTmuxWindow(
                id: "repo:0",
                sessionName: "repo",
                windowIndex: 0,
                windowName: "split",
                windowLayout: "two-pane-layout",
                isWindowActive: true,
                panes: [pane1, pane2]
            )

            let scoped1 = try #require(window.scopedToPane(paneID: "%1"))
            #expect(scoped1.panes.map(\.paneId) == ["%1"])
            #expect(scoped1.windowLayout.isEmpty)
            let scoped2 = try #require(window.scopedToPane(paneID: "%2"))
            #expect(scoped2.panes.map(\.paneId) == ["%2"])

            let localRoom = LocalRoom(sessionName: "repo", windows: [window])
            let remaining = try #require(
                localRoom.excludingClaimedPanes(
                    hostID: hostID,
                    claimedAgentIDs: [AgentID(hostID: hostID, paneID: pane1UUID)]
                )
            )
            #expect(remaining.windows.count == 1)
            #expect(remaining.windows[0].panes.map(\.paneId) == ["%2"])

            #expect(
                localRoom.excludingClaimedPanes(
                    hostID: hostID,
                    claimedAgentIDs: [
                        AgentID(hostID: hostID, paneID: pane1UUID),
                        AgentID(hostID: hostID, paneID: pane2UUID),
                    ]
                ) == nil
            )
        }

        @Test("AgentNotesStore anti-pruning preserves Room Notes when offline/unconfigured and when owned by localHostID with zero local panes")
        @MainActor
        func notesStoreAntiPruningAndZeroLocalPaneOwnership() async throws {
            let roomID = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: roomID)

            try await withDependencies {
                $0.date = .constant(Date(timeIntervalSince1970: 1_760_000_000))
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .inMemory()
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
            } operation: {
                let notesStore = AgentNotesStore()
                let createdID = try #require(try notesStore.save("Design Spec — Keep forever", for: scope))
                #expect(notesStore.notes(for: scope).map(\.id) == [createdID])

                // 1. Offline/initializing reconcile (`allowPruning: false`) with empty live panes MUST NOT prune Notes.
                notesStore.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [], allowPruning: false)
                await notesStore.flushPersistence()
                #expect(notesStore.notes(for: scope).map(\.id) == [createdID])

                // 2. Authoritative reconcile (`allowPruning: true`) including Room ID in `resourceRoomIDs` (from `notesRoomIDs(ownedBy:)`)
                //    preserves Notes even when there are 0 local tmux panes!
                notesStore.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [roomID], allowPruning: true)
                await notesStore.flushPersistence()
                #expect(notesStore.notes(for: scope).map(\.id) == [createdID])

                // 3. Authoritative reconcile with Room ID no longer owned prunes cleanly.
                notesStore.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [], allowPruning: true)
                await notesStore.flushPersistence()
                #expect(notesStore.notes(for: scope).isEmpty)

                // 4. AppCoordinator.ownsNotesForRoom recognizes locally-owned WorkspaceRoom even with zero local tmux panes.
                let coordinator = AppCoordinator()
                let localHostID = UUID()
                let otherHostID = UUID()
                let localOwnedRoom = WorkspaceRoom(id: roomID, name: "Cross-Host Room", notesHostID: localHostID)
                let remoteOwnedRoom = WorkspaceRoom(name: "Remote Notes Room", notesHostID: otherHostID)
                let snapshot = WorkspaceRoomsSnapshot(revision: 1, rooms: [localOwnedRoom, remoteOwnedRoom])
                let recovery = WorkspaceRecoveryController(
                    store: .inMemory(),
                    tmux: WorkspaceTmuxClient(
                        capture: { .init(serverID: "1:1", sessions: []) },
                        restore: { _ in .init(state: .init(serverID: "1:1", sessions: []), failures: [], createdPaneIDs: []) }
                    ),
                    system: .init(bootID: { "test-boot" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                    mode: { .layoutAndAgents },
                    captureExtras: { $0 },
                    present: { _, _ in },
                    resumeAgents: { source, _, _, _ in (source, []) },
                    resolveHostID: { _ in localHostID }
                )
                await recovery.start(periodic: false)
                coordinator.workspaceRecovery = recovery
                coordinator.workspaceRoomStore.configureTransports(
                    localHost: WorkspaceRoomHostTransport { _ in
                        WorkspaceRoomsResponse(snapshot: snapshot)
                    },
                    remoteHostProvider: nil
                )
                coordinator.workspaceRoomStore.configureSource(.localHost(hostID: localHostID))
                _ = await coordinator.workspaceRoomStore.refresh()

                #expect(coordinator.workspaceRoomStore.isAuthoritativeForNotesReconcile)
                #expect(coordinator.ownsNotesForRoom(localOwnedRoom.id))
                #expect(!coordinator.ownsNotesForRoom(remoteOwnedRoom.id))
            }
        }

        @Test("Workflow ledger schema 17->18 preserves single-Host workflows/history verbatim, prunes retired trial projectID entries, and writes schema-17 backup")
        func workflowLedgerSchema17To18Upgrade() async throws {
            let dir = try makeTempDir("ctrlx-wf-schema18")
            defer { try? FileManager.default.removeItem(at: dir) }
            let ledgerURL = dir.appendingPathComponent("ledger.json")
            let hostID = UUID()

            let singleNode = AgentWorkflowNode(name: "Build", content: .init(text: "Build single"))
            let singleDef = AgentWorkflowDefinition(
                name: "Single Host Preserved",
                hostID: hostID,
                nodes: [singleNode],
                edges: [],
                entryNodeID: singleNode.id
            )
            let trialNode = AgentWorkflowNode(name: "Cross", content: .init(text: "Retired trial"))
            let trialDef = AgentWorkflowDefinition(
                name: "Retired Trial Project WF",
                hostID: hostID,
                nodes: [trialNode],
                edges: [],
                entryNodeID: trialNode.id
            )
            let singleRun = AgentWorkflowRun(
                definition: singleDef,
                instances: [],
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                authorizationExpiresAt: Date(timeIntervalSince1970: 1_700_003_600)
            )
            let trialRun = AgentWorkflowRun(
                definition: trialDef,
                instances: [],
                createdAt: Date(timeIntervalSince1970: 1_700_000_100),
                authorizationExpiresAt: Date(timeIntervalSince1970: 1_700_003_700)
            )

            // Seed a valid archive, then patch JSON to schemaVersion 17 with legacy `"projectID"` on trialDef & trialRun.
            let seedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            _ = try await seedStore.saveDefinition(singleDef, expectedRevision: nil)
            let encoder = JSONEncoder()
            let archive = AgentWorkflowArchive(
                schemaVersion: 17,
                hostID: hostID,
                definitions: [singleDef, trialDef],
                instances: [],
                runs: [singleRun, trialRun]
            )
            let encoded = try encoder.encode(archive)
            var json = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            json["schemaVersion"] = 17
            var defs = try #require(json["definitions"] as? [[String: Any]])
            defs[1]["projectID"] = UUID().uuidString
            json["definitions"] = defs
            var runs = try #require(json["runs"] as? [[String: Any]])
            var runDef = try #require(runs[1]["definition"] as? [String: Any])
            runDef["projectID"] = UUID().uuidString
            runs[1]["definition"] = runDef
            json["runs"] = runs
            try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]).write(to: ledgerURL)

            // Reopen with upgraded schema 18 store.
            let upgradedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            let snapshot = try await upgradedStore.snapshot()

            // Single-Host definition & run history preserved 100% verbatim!
            #expect(snapshot.schemaVersion == AgentWorkflowArchive.currentSchemaVersion)
            #expect(snapshot.definitions.map(\.id) == [singleDef.id])
            #expect(snapshot.definitions.first?.name == "Single Host Preserved")
            #expect(snapshot.runs.map(\.id) == [singleRun.id])

            // Retired trial projectID definition & run were pruned (NEVER downgraded to single-Host!).
            #expect(!snapshot.definitions.contains { $0.id == trialDef.id })
            #expect(!snapshot.runs.contains { $0.id == trialRun.id })

            // Schema-17 backup file exists on disk.
            let backupURL = ledgerURL.appendingPathExtension("schema-17.backup")
            #expect(FileManager.default.fileExists(atPath: backupURL.path))

            // Reopening after upgrade succeeds idempotently.
            let reopenedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostID)
            let reopenedSnapshot = try await reopenedStore.snapshot()
            #expect(reopenedSnapshot.definitions.map(\.id) == [singleDef.id])
            #expect(reopenedSnapshot.runs.map(\.id) == [singleRun.id])
        }

        @Test("AgentWorkflowDelegatedStore schema 1->2 cleanly resets retired trial delegated ledger without error")
        func delegatedStoreSchema1To2Reset() async throws {
            let dir = try makeTempDir("ctrlx-delegated-schema2")
            defer { try? FileManager.default.removeItem(at: dir) }
            let fileURL = dir.appendingPathComponent("delegated-ledger.json")
            let hostID = UUID()

            // Seed a retired v1 delegated ledger file.
            let legacyJSON = """
            {"schemaVersion":1,"hostID":"\(hostID.uuidString)","reservations":[],"invocations":[],"releasedRunIDs":[],"revocationSequence":3}
            """
            try Data(legacyJSON.utf8).write(to: fileURL)

            let store = AgentWorkflowDelegatedStore(fileURL: fileURL, hostID: hostID)
            let snap = try await store.snapshot()
            #expect(snap.reservations.isEmpty)
            #expect(snap.schemaVersion == DelegatedWorkflowArchive.currentSchemaVersion)
        }

        @Test("Switching Relay accounts X -> Y -> restart -> X preserves zero-local-pane Room Notes while same-account deletion and legacy closes still prune (#1)")
        @MainActor
        func accountSwitchPreservesZeroLocalPaneRoomNotesAcrossRestart() async throws {
            let roomX = UUID()
            let roomY = UUID()
            let legacySession = UUID()
            let scopeX = RoomNoteScope(hostID: nil, roomID: roomX)
            let scopeLegacy = RoomNoteScope(hostID: nil, roomID: legacySession)
            let sharedStorage = RoomNotesStorageClient.inMemory()

            try await withDependencies {
                $0.date = .constant(Date(timeIntervalSince1970: 1_760_000_000))
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = sharedStorage
            } operation: {
                let store1 = AgentNotesStore()
                store1.tagWorkspaceSource("relay:acct-X", for: scopeX)
                let noteXID = try #require(try store1.save("Account X cross-host note", for: scopeX))
                _ = try #require(try store1.save("Legacy untagged note", for: scopeLegacy))

                // 1. Account X authoritative sync retains X's note and stamps its source key on disk.
                store1.reconcile(
                    hostID: nil,
                    livePanes: [],
                    resourceRoomIDs: [roomX, legacySession],
                    workspaceRoomIDs: [roomX],
                    workspaceSourceKey: "relay:acct-X",
                    allowPruning: true
                )
                await store1.flushPersistence()
                #expect(store1.notes(for: scopeX).map(\.id) == [noteXID])

                // 2. Switch to Account Y and complete Y's first authoritative online sync (`allowPruning: true`,
                //    only `roomY` present): Account X's Room Notes MUST survive; untagged closed legacy note prunes.
                store1.reconcile(
                    hostID: nil,
                    livePanes: [],
                    resourceRoomIDs: [roomY],
                    workspaceRoomIDs: [roomY],
                    workspaceSourceKey: "relay:acct-Y",
                    allowPruning: true
                )
                await store1.flushPersistence()
                #expect(store1.notes(for: scopeX).map(\.id) == [noteXID])
                #expect(store1.notes(for: scopeLegacy).isEmpty)

                // 3. Simulate Host restart while signed in to Account Y, then reconcile again under Y.
                let restartedStore = AgentNotesStore()
                restartedStore.reconcile(
                    hostID: nil,
                    livePanes: [],
                    resourceRoomIDs: [roomY],
                    workspaceRoomIDs: [roomY],
                    workspaceSourceKey: "relay:acct-Y",
                    allowPruning: true
                )
                await restartedStore.flushPersistence()
                #expect(restartedStore.notes(for: scopeX).map(\.id) == [noteXID])

                // 4. Switch back to Account X with roomX still present -> note readable!
                restartedStore.reconcile(
                    hostID: nil,
                    livePanes: [],
                    resourceRoomIDs: [roomX],
                    workspaceRoomIDs: [roomX],
                    workspaceSourceKey: "relay:acct-X",
                    allowPruning: true
                )
                await restartedStore.flushPersistence()
                #expect(restartedStore.notes(for: scopeX).map(\.id) == [noteXID])

                // 5. Explicitly delete roomX while signed in to Account X -> same-account authoritative reconcile prunes cleanly!
                restartedStore.reconcile(
                    hostID: nil,
                    livePanes: [],
                    resourceRoomIDs: [],
                    workspaceRoomIDs: [],
                    workspaceSourceKey: "relay:acct-X",
                    allowPruning: true
                )
                await restartedStore.flushPersistence()
                #expect(restartedStore.notes(for: scopeX).isEmpty)
            }
        }

        @Test("Directory matching never re-selects excluded live multi-directory sessions via resourceRooms or conflicting recentSession (#4)")
        func directoryMatchingExcludesLiveMultiDirViaResourceRoomsAndRecent() throws {
            let dir = try makeTempDir("ctrlx-dir-res-filter")
            defer { try? FileManager.default.removeItem(at: dir) }
            let pathA = dir.appendingPathComponent("repoA").path
            let pathB = dir.appendingPathComponent("repoB").path
            let pathOnlyResource = dir.appendingPathComponent("resourceOnly").path
            try FileManager.default.createDirectory(atPath: pathA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: pathB, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: pathOnlyResource, withIntermediateDirectories: true)

            let canonicalA = HostDirectoryPath.canonicalize(pathA)
            let canonicalResource = HostDirectoryPath.canonicalize(pathOnlyResource)
            let multiDirSessionID = UUID()
            let resourceOnlyID = UUID()

            // Production `resourceRooms` includes active sessions using their first pane's directory (`pathA`).
            let panes = [
                PaneInfo(
                    paneId: "%1", target: "mixed:0.0", sessionName: "mixed",
                    windowIndex: 0, paneIndex: 0, command: "zsh", currentPath: pathA,
                    width: 120, height: 40, isActive: true,
                    workspaceIdentity: WorkspacePaneIdentity(serverID: "1:1", sessionID: multiDirSessionID, windowID: UUID(), paneID: UUID())
                ),
                PaneInfo(
                    paneId: "%2", target: "mixed:1.0", sessionName: "mixed",
                    windowIndex: 1, paneIndex: 0, command: "zsh", currentPath: pathB,
                    width: 120, height: 40, isActive: false,
                    workspaceIdentity: WorkspacePaneIdentity(serverID: "1:1", sessionID: multiDirSessionID, windowID: UUID(), paneID: UUID())
                ),
            ]
            let resourceRooms = [
                ResourceRoom(id: multiDirSessionID, name: "mixed", directory: pathA),
                ResourceRoom(id: resourceOnlyID, name: "res-only", directory: pathOnlyResource),
            ]
            let conflictingRecent = HostDirectorySession(sessionName: "mixed", sessionID: multiDirSessionID, canonicalPath: canonicalA)

            // Live multi-directory session MUST NOT be matched via Stage 3 (`recentSession`) or Stage 4 (`resourceRooms`).
            let matchA = HostDirectoryCoordinator.matchingSingleDirectorySession(
                for: canonicalA,
                panes: panes,
                resourceRooms: resourceRooms,
                recentSession: conflictingRecent
            )
            #expect(matchA == nil)

            // Preserved path: truly pane-less resource-only room still matches cleanly!
            let matchResource = HostDirectoryCoordinator.matchingSingleDirectorySession(
                for: canonicalResource,
                panes: panes,
                resourceRooms: resourceRooms
            )
            #expect(matchResource?.sessionName == "res-only")
            #expect(matchResource?.sessionID == resourceOnlyID)
        }

        @Test("Directory reuse post-launch failure does not invoke createSession a second time (#5)")
        @MainActor
        func directoryReusePostLaunchFailureNeverDoubleLaunches() async throws {
            let dir = try makeTempDir("ctrlx-dir-single-launch")
            defer { try? FileManager.default.removeItem(at: dir) }
            let repoPath = dir.appendingPathComponent("app").path
            try FileManager.default.createDirectory(atPath: repoPath, withIntermediateDirectories: true)
            let canonicalRepo = HostDirectoryPath.canonicalize(repoPath)
            let resourceID = UUID()

            let newSessionStarts = LockIsolated(0)
            let sendKeysStarts = LockIsolated(0)

            await withDependencies {
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    let joined = args.joined(separator: " ")
                    if joined.contains("list-panes") {
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no server running".utf8))
                    }
                    if joined.contains("new-session") {
                        newSessionStarts.withValue { $0 += 1 }
                        return ProcessResult(exitCode: 0, stdout: Data("123:456\u{1f}%9\n".utf8), stderr: Data())
                    }
                    if joined.contains("send-keys") {
                        sendKeysStarts.withValue { $0 += 1 }
                        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                    if joined.contains("display-message") {
                        // Simulate post-launch confirmation failure AFTER agent command already ran.
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("transient post-launch error".utf8))
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService()
                tmux.resourceRooms = [ResourceRoom(id: resourceID, name: "app", directory: canonicalRepo)]
                await tmux.directoryCoordinator.recordCreatedSession(
                    HostDirectorySession(sessionName: "app", sessionID: resourceID, canonicalPath: canonicalRepo)
                )

                await #expect(throws: Error.self) {
                    _ = try await tmux.createOrReuseDirectoryPane(
                        workingDirectory: repoPath,
                        preferredBaseName: "app",
                        runCommand: "echo start-agent"
                    )
                }

                #expect(newSessionStarts.value == 1)
                #expect(sendKeysStarts.value == 1)
            }
        }

        @Test("Remote CLI session.create on existing Directory preserves existing session metadata while fresh create applies metadata (#6)")
        @MainActor
        func remoteCLISessionCreatePreservesExistingSessionMetadata() async throws {
            let dir = try makeTempDir("ctrlx-cli-reuse")
            defer { try? FileManager.default.removeItem(at: dir) }
            let repoPath = dir.appendingPathComponent("repo").path
            try FileManager.default.createDirectory(atPath: repoPath, withIntermediateDirectories: true)

            let sentCommands = LockIsolated<[CommandType]>([])
            let makeTransport: @Sendable (Bool) -> CLIRemoteHostBridge.Transport = { sessionWasCreated in
                CLIRemoteHostBridge.Transport(
                    pairID: "pair-remote",
                    hostName: "Office",
                    state: SessionStateMessage(
                        pairId: "pair-remote",
                        paneStates: [:],
                        supportsSessionPinning: true,
                        supportsSessionCreateIfMissing: true
                    ),
                    hasReceivedState: { true },
                    rooms: { [] },
                    roomNamed: { _ in nil },
                    windows: { [] },
                    panes: { [] },
                    paneState: { _ in nil },
                    projects: { [] },
                    sendCommand: { command, _, _ in
                        sentCommands.withValue { $0.append(command) }
                        if case .createTmuxSession = command {
                            return CommandResponseMessage(
                                commandId: UUID(),
                                success: true,
                                paneId: "%7",
                                sessionName: "existing-dir-session",
                                sessionCreated: sessionWasCreated
                            )
                        }
                        return CommandResponseMessage(commandId: UUID(), success: true)
                    },
                    submitAgentResponse: { _, _, _, _ in true }
                )
            }

            let operatorProc = PluginIngressPeer.Process(
                processID: 940,
                parentProcessID: 1,
                userID: 501,
                startSeconds: 10,
                startMicroseconds: 0
            )
            let operatorPeer = try #require(
                PluginIngressPeer.capture(peerPID: 940, userID: 501) { $0 == 940 ? operatorProc : nil }
            )
            let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

            // 1. Directory reused (`sessionCreated: false`) -> MUST NOT send SetSessionDescription / Color / Emoji / Pinned!
            let reusedResp = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(
                    id: "cli-reuse-1",
                    method: "session.create",
                    params: [
                        "host": .string("pair-remote"),
                        "name": .string("new-name"),
                        "path": .string(repoPath),
                        "title": .string("Should Not Overwrite"),
                        "color": .string("blue"),
                        "emoji": .string("🚀"),
                        "pinned": .bool(true),
                    ]
                ),
                transport: makeTransport(false),
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(reusedResp.error == nil)
            #expect(reusedResp.result?["created"]?.boolValue == false)
            #expect(reusedResp.result?["pane_id"]?.stringValue == "%7")
            #expect(sentCommands.value.count == 1)

            // 2. Preserved path: fresh create (`sessionCreated: true`) applies metadata as expected.
            sentCommands.setValue([])
            let createdResp = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(
                    id: "cli-create-2",
                    method: "session.create",
                    params: [
                        "host": .string("pair-remote"),
                        "name": .string("fresh-room"),
                        "path": .string(repoPath),
                        "title": .string("Fresh Title"),
                        "color": .string("blue"),
                        "emoji": .string("🚀"),
                        "pinned": .bool(true),
                    ]
                ),
                transport: makeTransport(true),
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(createdResp.error == nil)
            #expect(createdResp.result?["created"]?.boolValue == true)
            #expect(sentCommands.value.count == 5)
        }

        @Test("Workflow auto-create with explicit directory B on existing Room in directory A diverts out of session A while same directory stays in session A (#7)")
        @MainActor
        func workflowAutoCreateRespectsSingleDirectoryBoundary() throws {
            let dir = try makeTempDir("ctrlx-wf-dir-boundary")
            defer { try? FileManager.default.removeItem(at: dir) }
            let pathA = dir.appendingPathComponent("repoA").path
            let pathB = dir.appendingPathComponent("repoB").path
            try FileManager.default.createDirectory(atPath: pathA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: pathB, withIntermediateDirectories: true)

            let sessionID = UUID()
            let windowID = UUID()
            let paneID = UUID()
            let identity = WorkspacePaneIdentity(serverID: "1:1", sessionID: sessionID, windowID: windowID, paneID: paneID)
            let paneA = PaneInfo(
                paneId: "%1", target: "repoA:0.0", sessionName: "repoA",
                windowIndex: 0, paneIndex: 0, command: "codex", currentPath: pathA,
                width: 120, height: 40, isActive: true,
                directoryPath: HostDirectoryPath.canonicalize(pathA),
                workspaceIdentity: identity
            )

            try withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            } operation: {
                let coordinator = AppCoordinator()
                let roleID = UUID()
                let node = AgentWorkflowNode(name: "Worker", content: .init(text: "Work"))
                let def = AgentWorkflowDefinition(name: "WF", hostID: UUID(), nodes: [node], edges: [], entryNodeID: node.id)
                let run = AgentWorkflowRun(
                    definition: def,
                    instances: [],
                    createdAt: Date(timeIntervalSince1970: 1_760_000_000),
                    authorizationExpiresAt: Date(timeIntervalSince1970: 1_760_003_600)
                )
                let sessionRef = AgentWorkflowSessionReference(identity)

                // Different explicit directory B on existingRoom A -> MUST NOT target session A!
                let crossDirSpec = AgentWorkflowAgentLaunchSpec(
                    pluginID: "codex",
                    destination: .existingRoom,
                    session: sessionRef,
                    workingDirectory: pathB
                )
                let crossResolved = try coordinator.resolveWorkflowLaunchDestination(
                    run: run,
                    roleID: roleID,
                    roleName: "Worker",
                    spec: crossDirSpec,
                    panes: [paneA]
                )
                #expect(crossResolved.session == nil)
                #expect(crossResolved.workingDirectory == pathB)

                // Preserved path: same directory A on existingRoom A stays inside session A!
                let sameDirSpec = AgentWorkflowAgentLaunchSpec(
                    pluginID: "codex",
                    destination: .existingRoom,
                    session: sessionRef,
                    workingDirectory: pathA
                )
                let sameResolved = try coordinator.resolveWorkflowLaunchDestination(
                    run: run,
                    roleID: roleID,
                    roleName: "Worker",
                    spec: sameDirSpec,
                    panes: [paneA]
                )
                #expect(sameResolved.session?.sessionName == "repoA")
                #expect(sameResolved.session?.identity == identity)
            }
        }

        @Test("WorkspaceRecoveryCloseRequest single-pane guard prevents closing shared multi-pane windows while CloseTerminalTab supports .pane scope (#3)")
        func closeRequestSinglePaneGuardAndPaneScopeWire() throws {
            let sessionID = UUID()
            let windowID = UUID()
            let paneID = UUID()
            let identity = WorkspacePaneIdentity(serverID: "100:200", sessionID: sessionID, windowID: windowID, paneID: paneID)
            let output = "100:200\u{1f}$0\u{1f}\(sessionID.uuidString)\u{1f}$0\u{1f}@1\u{1f}\(sessionID.uuidString)\n"
            let request = try WorkspaceRecoveryCloseRequest(kind: .session, output: output, expected: identity, tabWindowID: "@1")

            let guardedArgs = request.arguments(keepingResourceRoom: false, requireSinglePane: true)
            #expect(guardedArgs.joined(separator: " ").contains("#{==:#{window_panes},1}"))

            let defaultArgs = request.arguments(keepingResourceRoom: false, requireSinglePane: false)
            #expect(!defaultArgs.joined(separator: " ").contains("#{==:#{window_panes},1}"))

            let paneSpec = CloseTerminalTab(
                sessionName: "dir-a",
                windowID: "@1",
                scope: .pane,
                paneID: "%1",
                requireSinglePane: nil
            )
            let roundTripped = try JSONDecoder().decode(CloseTerminalTab.self, from: JSONEncoder().encode(paneSpec))
            #expect(roundTripped == paneSpec)
            #expect(roundTripped.scope == .pane)
            #expect(roundTripped.paneID == "%1")
        }

        @Test("SidebarRoomCycling prioritizes Activity First unified Rooms without duplication (#15)")
        func sidebarRoomCyclingPrioritizesActivityFirstUnifiedRooms() {
            let activeRoomID = UUID()
            let quietRoomID = UUID()
            let items = SidebarRoomCycling.visibleOrder(
                groupingMode: .activityFirst,
                workspaceRooms: [quietRoomID, activeRoomID],
                pinnedRooms: [],
                activeRooms: [.workspaceRoom(id: activeRoomID)],
                recentRooms: [],
                isRecentCollapsed: false,
                localRooms: ["fallback"],
                isLocalExpanded: true,
                remoteHosts: []
            )
            #expect(items.map(\.selection) == [
                .workspaceRoom(id: activeRoomID),
                .workspaceRoom(id: quietRoomID),
                .local(sessionName: "fallback"),
            ])
            #expect(items[0].scrollID == SidebarRoomCycling.aggregateScrollID(for: .workspaceRoom(id: activeRoomID)))
        }

        @Test("Reusing a resource-only Directory preserves real serverID even when tmux.panes stays stale/empty (#5)")
        @MainActor
        func resourceOnlyDirectoryReusePreservesRealServerID() async throws {
            let dir = try makeTempDir("ctrlx-dir-res-serverid")
            defer { try? FileManager.default.removeItem(at: dir) }
            let repoPath = dir.appendingPathComponent("app").path
            try FileManager.default.createDirectory(atPath: repoPath, withIntermediateDirectories: true)
            let canonicalRepo = HostDirectoryPath.canonicalize(repoPath)
            let resourceID = UUID()
            let newSessionStarts = LockIsolated(0)

            try await withDependencies {
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    let joined = args.joined(separator: " ")
                    if joined.contains("list-panes") {
                        // Simulate stale/empty refresh result so self.panes remains empty.
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no server running".utf8))
                    }
                    if joined.contains("new-session") {
                        newSessionStarts.withValue { $0 += 1 }
                        return ProcessResult(exitCode: 0, stdout: Data("987:654\u{1f}%11\n".utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService()
                tmux.resourceRooms = [ResourceRoom(id: resourceID, name: "app", directory: canonicalRepo)]

                let created = try await tmux.createOrReuseDirectoryPane(
                    workingDirectory: repoPath,
                    preferredBaseName: "app",
                    runCommand: nil
                )
                #expect(created.sessionName == "app")
                #expect(created.paneId == "%11")
                #expect(created.serverID == "987:654")
                #expect(created.created == false)
                #expect(newSessionStarts.value == 1)
            }
        }

        @Test("Remote CLI session.create preserves explicit named-session creation while agent.launch opts into Directory reuse (#6)")
        @MainActor
        func remoteCLISessionCreateVsAgentLaunchDirectoryReuseFlag() async throws {
            let dir = try makeTempDir("ctrlx-cli-explicit-create")
            defer { try? FileManager.default.removeItem(at: dir) }
            let repoPath = dir.appendingPathComponent("repo").path
            try FileManager.default.createDirectory(atPath: repoPath, withIntermediateDirectories: true)

            let capturedSpecs = LockIsolated<[CreateTmuxSession]>([])
            let transport = CLIRemoteHostBridge.Transport(
                pairID: "pair-remote",
                hostName: "Office",
                state: SessionStateMessage(
                    pairId: "pair-remote",
                    paneStates: [:],
                    supportsAgentWindowLaunch: true,
                    supportsSessionCreateIfMissing: true
                ),
                hasReceivedState: { true },
                rooms: { [] },
                roomNamed: { _ in nil },
                windows: { [] },
                panes: { [] },
                paneState: { _ in nil },
                projects: { [] },
                sendCommand: { command, _, _ in
                    if case let .createTmuxSession(spec) = command {
                        capturedSpecs.withValue { $0.append(spec) }
                        return CommandResponseMessage(
                            commandId: UUID(),
                            success: true,
                            paneId: "%2",
                            sessionName: spec.sessionName,
                            sessionCreated: true
                        )
                    }
                    return CommandResponseMessage(commandId: UUID(), success: true)
                },
                submitAgentResponse: { _, _, _, _ in true }
            )

            let operatorProc = PluginIngressPeer.Process(
                processID: 941,
                parentProcessID: 1,
                userID: 501,
                startSeconds: 10,
                startMicroseconds: 0
            )
            let operatorPeer = try #require(
                PluginIngressPeer.capture(peerPID: 941, userID: 501) { $0 == 941 ? operatorProc : nil }
            )
            let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

            // 1. Explicit `session.create(name: B, path: D, if_missing: false)` MUST leave reuseDirectorySession nil/false.
            let createResp = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(
                    id: "cli-explicit-1",
                    method: "session.create",
                    params: [
                        "host": .string("pair-remote"),
                        "name": .string("B"),
                        "path": .string(repoPath),
                        "if_missing": .bool(false),
                    ]
                ),
                transport: transport,
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(createResp.error == nil)
            #expect(capturedSpecs.value.last?.sessionName == "B")
            #expect(capturedSpecs.value.last?.reuseDirectorySession != true)

            // 2. Preserved path: `project.start` sets `reuseDirectorySession == true` and wire round-trips cleanly.
            let launchResp = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(
                    id: "cli-launch-1",
                    method: "project.start",
                    params: [
                        "host": .string("pair-remote"),
                        "path": .string(repoPath),
                        "plugin_id": .string("codex"),
                    ]
                ),
                transport: transport,
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(launchResp.error == nil)
            let launchSpec = try #require(capturedSpecs.value.last)
            #expect(launchSpec.reuseDirectorySession == true)
            let roundTripped = try JSONDecoder().decode(CreateTmuxSession.self, from: JSONEncoder().encode(launchSpec))
            #expect(roundTripped.reuseDirectorySession == true)
        }

        @Test("TmuxWindowCreation.routesToDistinctDirectory separates distinct directories and worktrees while keeping same-directory and Orbie sessions (#7a/#7b)")
        @MainActor
        func tmuxWindowCreationRoutesDistinctDirectoryAndWorktree() throws {
            let dir = try makeTempDir("ctrlx-win-route")
            defer { try? FileManager.default.removeItem(at: dir) }
            let pathA = dir.appendingPathComponent("repo-main").path
            let pathWorktreeB = dir.appendingPathComponent("repo-wt-b").path
            try FileManager.default.createDirectory(atPath: pathA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: pathWorktreeB, withIntermediateDirectories: true)

            let tmux = TmuxService()
            let resourceID = UUID()
            tmux.resourceRooms = [
                ResourceRoom(id: resourceID, name: "repo-main", directory: HostDirectoryPath.canonicalize(pathA)),
            ]

            #expect(TmuxWindowCreation.routesToDistinctDirectory(
                sessionName: "repo-main",
                workingDirectory: pathWorktreeB,
                resourceSessionID: resourceID,
                tmux: tmux
            ))
            #expect(!TmuxWindowCreation.routesToDistinctDirectory(
                sessionName: "repo-main",
                workingDirectory: pathA,
                resourceSessionID: resourceID,
                tmux: tmux
            ))
        }

        @Test("Unified Room Fork candidate filtering never falls through to a sibling Room's pane in the same physical window (#14a)")
        @MainActor
        func unifiedRoomForkNeverBleedsOntoSiblingPaneInSharedWindow() {
            let sessionID = UUID()
            let windowID = UUID()
            let paneAIdentity = WorkspacePaneIdentity(serverID: "1:1", sessionID: sessionID, windowID: windowID, paneID: UUID())
            let paneBIdentity = WorkspacePaneIdentity(serverID: "1:1", sessionID: sessionID, windowID: windowID, paneID: UUID())

            // Pane A (Room R1): plain shell, not forkable.
            let paneA = PaneState(paneId: "%1", sessionName: "shared", tmuxWindowId: "@1", paneIndex: 0, currentPath: "/tmp/repo", workspaceIdentity: paneAIdentity)
            // Pane B (Room R2): forkable Codex agent in the SAME physical window.
            var paneB = PaneState(paneId: "%2", sessionName: "shared", tmuxWindowId: "@1", paneIndex: 1, currentPath: "/tmp/repo", workspaceIdentity: paneBIdentity)
            paneB.claudeSessionID = UUID().uuidString
            paneB.agentSession = AgentSession(paneId: "%2", pluginID: "codex")

            // Passing the whole window would erroneously fall through to Room R2's pane B!
            #expect(AgentForkConfiguration.orderedSources(panes: [paneA, paneB], focusedPaneID: "%1").first?.paneID == "%2")

            // Restricting to ONLY Room R1's member pane yields empty (Fork disabled), while Room R2's member pane still forks.
            #expect(AgentForkConfiguration.orderedSources(panes: [paneA], focusedPaneID: "%1").isEmpty)
            #expect(AgentForkConfiguration.orderedSources(panes: [paneB], focusedPaneID: "%2").first?.paneID == "%2")
        }

        @Test("Resource-only Directory reuse forwards Fork expectedSourcePaneID and expectedSourceIdentity guard into tmux (#7b-3)")
        @MainActor
        func resourceOnlyDirectoryReuseForwardsForkSourceGuard() async throws {
            let dir = try makeTempDir("ctrlx-dir-res-fork-guard")
            defer { try? FileManager.default.removeItem(at: dir) }
            let repoPath = dir.appendingPathComponent("app").path
            try FileManager.default.createDirectory(atPath: repoPath, withIntermediateDirectories: true)
            let canonicalRepo = HostDirectoryPath.canonicalize(repoPath)
            let resourceID = UUID()
            let sourceIdentity = WorkspacePaneIdentity(
                serverID: "55:66",
                sessionID: UUID(),
                windowID: UUID(),
                paneID: UUID()
            )
            let capturedNewSessionArgs = LockIsolated<[String]>([])

            try await withDependencies {
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    let joined = args.joined(separator: " ")
                    if joined.contains("list-panes") {
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no server running".utf8))
                    }
                    if joined.contains("new-session") {
                        capturedNewSessionArgs.setValue(args)
                        return ProcessResult(exitCode: 0, stdout: Data("55:66\u{1f}%14\n".utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService()
                tmux.resourceRooms = [ResourceRoom(id: resourceID, name: "app", directory: canonicalRepo)]

                let created = try await tmux.createOrReuseDirectoryPane(
                    workingDirectory: repoPath,
                    preferredBaseName: "app",
                    runCommand: nil,
                    expectedSourcePaneID: "%3",
                    expectedSourceIdentity: sourceIdentity
                )
                #expect(created.paneId == "%14")
                #expect(created.serverID == "55:66")
                let joined = capturedNewSessionArgs.value.joined(separator: " ")
                #expect(joined.contains("if-shell"))
                #expect(joined.contains(sourceIdentity.paneID.uuidString))
                #expect(joined.contains("%3"))
            }
        }

        @Test("PaneSurfaceRetry.localPaneIdentity retries delayed identity on routed Directory Fork and rejects mismatched serverID or source pane (#7b-2/#12a)")
        @MainActor
        func routedDirectoryForkRetriesDelayedIdentityAndRejectsMismatchedServer() async {
            let sourcePaneID = UUID()
            let newSessionID = UUID()
            let newWindowID = UUID()
            let newPaneID = UUID()
            let routedIdentity = WorkspacePaneIdentity(
                serverID: "10:100",
                sessionID: newSessionID,
                windowID: newWindowID,
                paneID: newPaneID
            )

            // Frame 1: window exists in "dir-b" with nil workspaceIdentity; Frame 2: identity arrives.
            var frame = 0
            let delayedOutcome = await PaneSurfaceRetry.localPaneIdentity(
                for: "%9",
                serverID: "10:100",
                expectedSession: nil,
                expectedSessionName: "dir-b",
                excludedPaneID: sourcePaneID,
                attempts: 3,
                delay: .milliseconds(1),
                windows: {
                    let pane = PaneInfo(
                        paneId: "%9",
                        target: "dir-b:0.0",
                        sessionName: "dir-b",
                        windowIndex: 0,
                        tmuxWindowId: "@9",
                        paneIndex: 0,
                        command: "codex",
                        currentPath: "/tmp/dir-b",
                        width: 120,
                        height: 40,
                        isActive: true,
                        workspaceIdentity: frame >= 1 ? routedIdentity : nil,
                        tmuxServerID: "10:100"
                    )
                    return LocalTmuxWindow.groupPanes([pane])
                },
                refresh: { frame += 1 }
            )
            if case let .resolved(window, identity) = delayedOutcome {
                #expect(window.sessionName == "dir-b")
                #expect(identity == routedIdentity)
            } else {
                Issue.record("Expected delayed routed identity to resolve cleanly, got \(delayedOutcome)")
            }

            // Mismatched serverID (new tmux generation reusing %9) must NOT resolve!
            let restartedIdentity = WorkspacePaneIdentity(
                serverID: "99:999",
                sessionID: newSessionID,
                windowID: newWindowID,
                paneID: newPaneID
            )
            let restartedOutcome = await PaneSurfaceRetry.localPaneIdentity(
                for: "%9",
                serverID: "10:100",
                expectedSession: nil,
                expectedSessionName: "dir-b",
                excludedPaneID: sourcePaneID,
                attempts: 1,
                delay: .milliseconds(1),
                windows: {
                    let pane = PaneInfo(
                        paneId: "%9",
                        target: "dir-b:0.0",
                        sessionName: "dir-b",
                        windowIndex: 0,
                        tmuxWindowId: "@9",
                        paneIndex: 0,
                        command: "codex",
                        currentPath: "/tmp/dir-b",
                        width: 120,
                        height: 40,
                        isActive: true,
                        workspaceIdentity: restartedIdentity,
                        tmuxServerID: "99:999"
                    )
                    return LocalTmuxWindow.groupPanes([pane])
                },
                refresh: { }
            )
            if case .resolved = restartedOutcome {
                Issue.record("Mismatched tmux server generation must not resolve")
            }
        }

        private func makeTmuxListPanesLine(
            paneID: String,
            sessionName: String,
            windowID: String = "@0",
            command: String = "codex",
            currentPath: String,
            directoryPath: String,
            identity: WorkspacePaneIdentity
        ) -> String {
            let sep = String(PaneInfo.fieldSeparator)
            return [
                paneID, sessionName, "0", "0", command, currentPath, "120", "40", "1", "", "", sessionName, "1",
                "", "", "", windowID, identity.serverID,
                identity.sessionID.uuidString, identity.windowID.uuidString, identity.paneID.uuidString,
                "$0", "", "", "", "", directoryPath,
            ].joined(separator: sep)
        }

        @Test("Self-hosted non-primary Host retains promoted Room Notes after last pane exits and across restart (#11)")
        @MainActor
        func selfHostedPromotedRoomNotesSurviveLastPaneExitAndRestart() async throws {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-promoted-notes-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let notesFile = tempDir.appendingPathComponent("agent-notes.json")

            let primaryHostA = UUID()
            let nonPrimaryHostB = UUID()
            let promotedSessionID = UUID()
            let primarySourceKey = "local:\(primaryHostA.uuidString)"
            let noteID = UUID()
            let liveIdentity = WorkspacePaneIdentity(
                serverID: "b:1",
                sessionID: promotedSessionID,
                windowID: UUID(),
                paneID: UUID()
            )
            let liveLine = makeTmuxListPanesLine(
                paneID: "%1",
                sessionName: "work",
                windowID: "@1",
                command: "zsh",
                currentPath: "/tmp/work",
                directoryPath: "/tmp/work",
                identity: liveIdentity
            )
            let hasLivePanes = LockIsolated(true)

            func makeHostBCoordinator() async -> AppCoordinator {
                let coordinator = AppCoordinator()
                await coordinator.agentNotes.ensureLoaded()
                let recovery = WorkspaceRecoveryController(
                    store: .inMemory(),
                    tmux: WorkspaceTmuxClient(
                        capture: { .init(serverID: "b:1", sessions: []) },
                        restore: { _ in .init(state: .init(serverID: "b:1", sessions: []), failures: [], createdPaneIDs: []) }
                    ),
                    system: .init(bootID: { "boot-b" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                    mode: { .layoutAndAgents },
                    captureExtras: { $0 },
                    present: { _, _ in },
                    resumeAgents: { source, _, _, _ in (source, []) },
                    resolveHostID: { _ in nonPrimaryHostB }
                )
                await recovery.start(periodic: false)
                coordinator.workspaceRecovery = recovery
                coordinator.workspaceRecoveryReady = true
                // Host B runs its own independent local Room store (does NOT contain A's promoted Room).
                coordinator.workspaceRoomStore.configureTransports(
                    localHost: WorkspaceRoomHostTransport { _ in
                        WorkspaceRoomsResponse(hostID: nonPrimaryHostB, snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: []))
                    },
                    remoteHostProvider: nil
                )
                coordinator.workspaceRoomStore.configureSource(.localHost(hostID: nonPrimaryHostB))
                _ = await coordinator.workspaceRoomStore.refresh()
                return coordinator
            }

            try await withDependencies {
                $0.date = .constant(Date(timeIntervalSince1970: 1_760_000_000))
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .fileBacked(url: notesFile)
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args.contains("list-panes") {
                        if hasLivePanes.value {
                            return ProcessResult(exitCode: 0, stdout: Data((liveLine + "\n").utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no server running on /tmp/tmux\n".utf8))
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let hostB = await makeHostBCoordinator()
                let panesBefore = await hostB.tmuxService.refreshPanes()
                #expect(panesBefore.count == 1)
                hostB.updateResourceRooms(panesBefore)

                // Existing note on Host B before promotion.
                _ = try hostB.agentNotes.save("Keep across exit", id: nil, for: RoomNoteScope(hostID: nil, roomID: promotedSessionID))
                await hostB.agentNotes.flushPersistence()

                // Primary Host A promotes B's live session and explicitly pins it with A's source key.
                let firstPinReply = try await hostB.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: promotedSessionID,
                        operation: .pinPromotionSource(sourceKey: primarySourceKey),
                        workspaceSourceKey: primarySourceKey
                    ),
                    senderID: "pair-a"
                )
                #expect(firstPinReply == .promotionPin(created: true))
                let duplicatePinReply = try await hostB.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: promotedSessionID,
                        operation: .pinPromotionSource(sourceKey: primarySourceKey),
                        workspaceSourceKey: primarySourceKey
                    ),
                    senderID: "pair-a"
                )
                #expect(duplicatePinReply == .promotionPin(created: false))
                #expect(
                    hostB.agentNotes.hasExternalPromotedWorkspaceSource(
                        for: RoomNoteScope(hostID: nil, roomID: promotedSessionID),
                        matching: primarySourceKey
                    )
                )

                // Last pane on Host B exits normally (no independent Files/Browser resources).
                hasLivePanes.setValue(false)
                let panesAfter = await hostB.tmuxService.refreshPanes()
                #expect(panesAfter.isEmpty)
                hostB.updateResourceRooms(panesAfter)
                await hostB.agentNotes.flushPersistence()

                // Host B's local reconcile MUST NOT prune the promoted Room's Notes!
                #expect(hostB.agentNotes.notes(for: RoomNoteScope(hostID: nil, roomID: promotedSessionID)).map(\.text) == ["Keep across exit"])
                // And primary Host A can still read & write Notes on B after the pane exited.
                _ = try await hostB.handleRoomNotes(
                    ManageRoomNotes(roomID: promotedSessionID, operation: .save(id: noteID, text: "Added after exit", expectedText: nil), workspaceSourceKey: primarySourceKey),
                    senderID: "pair-a"
                )
                await hostB.agentNotes.flushPersistence()

                // Cold restart of Host B: zero live panes, independent local store -> still retains and serves A's Notes!
                let restartedHostB = await makeHostBCoordinator()
                let restartedPanes = await restartedHostB.tmuxService.refreshPanes()
                restartedHostB.updateResourceRooms(restartedPanes)
                await restartedHostB.agentNotes.flushPersistence()
                #expect(restartedHostB.agentNotes.notes(for: RoomNoteScope(hostID: nil, roomID: promotedSessionID)).count == 2)
                let reply = try await restartedHostB.handleRoomNotes(
                    ManageRoomNotes(roomID: promotedSessionID, operation: .list, workspaceSourceKey: primarySourceKey),
                    senderID: "pair-a"
                )
                if case .chunk = reply {
                    // Expected readable chunk
                } else {
                    Issue.record("Expected chunk reply after Host B restart, got \(reply)")
                }

                // Unknown/unpinned UUID is still rejected with notFound.
                await #expect(throws: (any Error).self) {
                    _ = try await restartedHostB.handleRoomNotes(
                        ManageRoomNotes(roomID: UUID(), operation: .list, workspaceSourceKey: primarySourceKey),
                        senderID: "pair-a"
                    )
                }
            }
        }

        @Test("Remote promotion fails before creating a Room if Notes pinning fails in both self-hosted and Relay modes (#11)")
        @MainActor
        func remotePromotionFailsBeforeMutatingWhenNotesPinFails() async throws {
            let primaryHostA = UUID()
            let remoteSessionID = UUID()
            let promoteCalled = LockIsolated(false)

            await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .inMemory()
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
            } operation: {
                let hostA = AppCoordinator()
                hostA.workspaceRoomStore.configureTransports(
                    localHost: WorkspaceRoomHostTransport { _ in
                        promoteCalled.setValue(true)
                        return WorkspaceRoomsResponse(
                            hostID: primaryHostA,
                            snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: [])
                        )
                    },
                    remoteHostProvider: nil
                )
                hostA.workspaceRoomStore.configureSource(.localHost(hostID: primaryHostA))

                // Self-hosted: Host B is disconnected (no live viewer connection for "pair-b"): pinning MUST fail loudly!
                await #expect(throws: WorkspaceRoomError.self) {
                    _ = try await hostA.pinRemotePromotedRoomNotes(pairID: "pair-b", roomID: remoteSessionID)
                }
                #expect(!promoteCalled.value)

                // Hosted Relay mode ALSO requires remote Notes protection before committing promotion
                // so a last-pane exit before WS hint arrives cannot prune existing Notes (#11).
                hostA.workspaceRoomStore.configureSource(
                    .relayAccount(
                        accountID: "acct-1",
                        auth: RelayRoomsAuthContext(server: "https://relay.example.com", expectedAccountID: "acct-1")
                    )
                )
                await #expect(throws: WorkspaceRoomError.self) {
                    _ = try await hostA.pinRemotePromotedRoomNotes(pairID: "pair-b", roomID: remoteSessionID)
                }
                #expect(!promoteCalled.value)
            }
        }

        @Test("External Notes promotion pin survives last-pane-exit reconcile during staged disk write and throws if retries fail (#11)")
        @MainActor
        func externalPromotionPinPreservesNotesAcrossInFlightLastPaneExitAndThrowsOnUnpersisted() async throws {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-pin-inflight-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let notesFile = tempDir.appendingPathComponent("agent-notes.json")

            let primaryHostA = UUID()
            let nonPrimaryHostB = UUID()
            let promotedSessionID = UUID()
            let unrelatedSessionID = UUID()
            let primarySourceKey = "local:\(primaryHostA.uuidString)"
            let localSourceKey = "local:\(nonPrimaryHostB.uuidString)"
            let scope = RoomNoteScope(hostID: nil, roomID: promotedSessionID)

            final class BlockingGate: @unchecked Sendable {
                private let condition = NSCondition()
                private var opened = false

                func open() {
                    condition.lock()
                    opened = true
                    condition.broadcast()
                    condition.unlock()
                }

                func wait() {
                    condition.lock()
                    while !opened {
                        condition.wait()
                    }
                    condition.unlock()
                }
            }

            let suspendNextStage = LockIsolated(false)
            let stageEntered = BlockingGate()
            let releaseStage = BlockingGate()
            defer {
                stageEntered.open()
                releaseStage.open()
            }

            let baseStorage = RoomNotesStorageClient.fileBacked(url: notesFile)
            let interceptingStorage = RoomNotesStorageClient(
                load: baseStorage.load,
                save: baseStorage.save,
                stage: { data in
                    let shouldSuspend = suspendNextStage.withValue { flag -> Bool in
                        if flag {
                            flag = false
                            return true
                        }
                        return false
                    }
                    let staged = try baseStorage.stage!(data)
                    if shouldSuspend {
                        stageEntered.open()
                        releaseStage.wait()
                    }
                    return staged
                }
            )

            try await withDependencies {
                $0.date = .constant(Date(timeIntervalSince1970: 1_760_000_000))
                $0[PreferencesService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = interceptingStorage
            } operation: {
                let store = AgentNotesStore(loadsAsynchronously: false)
                _ = try store.save("Must survive exit mid-pin", id: nil, for: scope)
                _ = try store.save("Unrelated temp room", id: nil, for: RoomNoteScope(hostID: nil, roomID: unrelatedSessionID))
                await store.flushPersistence()

                // Suspend the staged write of pinExternalWorkspaceSource, then fire an empty
                // reconcile simulating both the promoted session's last pane and unrelated room exiting!
                suspendNextStage.setValue(true)
                let pinTask = Task {
                    try await store.pinExternalWorkspaceSource(primarySourceKey, for: scope)
                }
                await Task.detached { stageEntered.wait() }.value
                store.reconcile(
                    hostID: nil,
                    livePanes: [],
                    resourceRoomIDs: [],
                    workspaceRoomIDs: [],
                    workspaceSourceKey: localSourceKey,
                    allowPruning: true
                )
                releaseStage.open()

                let created = try await pinTask.value
                #expect(created)
                await store.flushPersistence()

                // Promoted Room's note and external pin MUST both survive while unrelated room pruned!
                #expect(store.notes(for: scope).map(\.text) == ["Must survive exit mid-pin"])
                #expect(store.hasExternalPromotedWorkspaceSource(for: scope, matching: primarySourceKey))
                #expect(store.notes(for: RoomNoteScope(hostID: nil, roomID: unrelatedSessionID)).isEmpty)

                // Cold reload from disk verifies both note and pin persisted cleanly.
                let reloaded = AgentNotesStore(loadsAsynchronously: false)
                #expect(reloaded.notes(for: scope).map(\.text) == ["Must survive exit mid-pin"])
                #expect(reloaded.hasExternalPromotedWorkspaceSource(for: scope, matching: primarySourceKey))
            }

            // Also verify 4 consecutive interrupted attempts throw instead of silently returning success.
            let extraRoomIDs = [UUID(), UUID(), UUID(), UUID(), UUID()]
            let conflictCount = LockIsolated(0)
            let storeHolder = LockIsolated<AgentNotesStore?>(nil)
            let retryStorage = RoomNotesStorageClient(
                load: { nil },
                save: { _ in },
                stage: { data in
                    // Only interrupt the 4 pinExternalWorkspaceSource attempts (not drainPendingReconciles writes).
                    let isPinAttempt = data.flatMap { String(bytes: $0, encoding: .utf8) }?.contains("externalPromotedSource") ?? false
                    if isPinAttempt {
                        let idx = conflictCount.withValue { count -> Int in
                            let current = count
                            count += 1
                            return current
                        }
                        if idx < 4 {
                            let remaining = Set(extraRoomIDs.dropFirst(idx + 1))
                            let reconciled = BlockingGate()
                            Task { @MainActor in
                                storeHolder.value?.reconcile(
                                    hostID: nil,
                                    livePanes: [],
                                    resourceRoomIDs: remaining.union([promotedSessionID]),
                                    workspaceRoomIDs: [],
                                    workspaceSourceKey: localSourceKey,
                                    allowPruning: true
                                )
                                reconciled.open()
                            }
                            reconciled.wait()
                        }
                    }
                    return .init(commit: {}, discard: {})
                }
            )
            try await withDependencies {
                $0.date = .constant(Date(timeIntervalSince1970: 1_760_000_000))
                $0[PreferencesService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = retryStorage
            } operation: {
                let store = AgentNotesStore(loadsAsynchronously: false)
                storeHolder.setValue(store)
                for id in extraRoomIDs {
                    _ = try store.save("note-\(id)", id: nil, for: RoomNoteScope(hostID: nil, roomID: id))
                }
                await store.flushPersistence()
                await #expect(throws: AgentNotesStore.NoteError.self) {
                    _ = try await store.pinExternalWorkspaceSource(primarySourceKey, for: scope)
                }
                #expect(!store.hasExternalPromotedWorkspaceSource(for: scope))
            }
        }

        @Test("Hosted Relay cross-Host promotion protects Notes across pre-WS exit, hint-refresh exit, and still prunes on real deletion (#11)")
        @MainActor
        func hostedRelayPromotionPreservesNotesWhenLastPaneExitsDuringHintRefresh() async throws {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-relay-promote-notes-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let notesFile = tempDir.appendingPathComponent("agent-notes.json")

            let hostB = UUID()
            let promotedSessionID = UUID()
            let accountKey = "relay:acct-hosted"
            let liveIdentity = WorkspacePaneIdentity(serverID: "b:1", sessionID: promotedSessionID, windowID: UUID(), paneID: UUID())
            let liveLine = makeTmuxListPanesLine(
                paneID: "%1",
                sessionName: "work",
                windowID: "@1",
                command: "zsh",
                currentPath: "/tmp/work",
                directoryPath: "/tmp/work",
                identity: liveIdentity
            )
            let hasLivePanes = LockIsolated(true)
            let listPhase = LockIsolated(1)
            let currentDate = LockIsolated(Date(timeIntervalSince1970: 1_760_000_000))
            let refresh3Entered = AsyncStream<Void>.makeStream()
            let releaseRefresh3 = AsyncStream<Void>.makeStream()
            defer {
                refresh3Entered.continuation.finish()
                releaseRefresh3.continuation.finish()
            }

            try await withDependencies {
                $0.date = .init { currentDate.value }
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .fileBacked(url: notesFile)
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args.contains("list-panes") {
                        if hasLivePanes.value {
                            return ProcessResult(exitCode: 0, stdout: Data((liveLine + "\n").utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no server running\n".utf8))
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[RelayRoomsClient.self].list = { _ in
                    let phase = listPhase.value
                    if phase == 1 {
                        return WorkspaceRoomsSnapshot(accountID: "acct-hosted", revision: 1, rooms: [])
                    }
                    if phase == 2 {
                        // Unrelated Room edit bumps revision 1 -> 2 BEFORE promotedSessionID arrives (#11)!
                        return WorkspaceRoomsSnapshot(
                            accountID: "acct-hosted",
                            revision: 2,
                            rooms: [WorkspaceRoom(id: UUID(), name: "unrelated", members: [])]
                        )
                    }
                    if phase == 3 {
                        refresh3Entered.continuation.yield()
                        for await _ in releaseRefresh3.stream {
                            break
                        }
                        return WorkspaceRoomsSnapshot(
                            accountID: "acct-hosted",
                            revision: 3,
                            rooms: [WorkspaceRoom(id: promotedSessionID, name: "work", notesHostID: hostB, members: [])]
                        )
                    }
                    if phase == 5 {
                        // Offline outage during TTL expiry verification (#11 #3).
                        throw WorkspaceRoomError(code: .offline, message: "Network unreachable.")
                    }
                    if phase == 6 {
                        // Reconnected fresh snapshot confirms committed Room exists!
                        return WorkspaceRoomsSnapshot(
                            accountID: "acct-hosted",
                            revision: 6,
                            rooms: [WorkspaceRoom(id: promotedSessionID, name: "work", notesHostID: hostB, members: [])]
                        )
                    }
                    return WorkspaceRoomsSnapshot(accountID: "acct-hosted", revision: 4, rooms: [])
                }
            } operation: {
                let hostBCoord = AppCoordinator()
                hostBCoord.sameSourcePromotedNoteClock = { currentDate.value }
                await hostBCoord.agentNotes.ensureLoaded()
                let recovery = WorkspaceRecoveryController(
                    store: .inMemory(),
                    tmux: WorkspaceTmuxClient(
                        capture: { .init(serverID: "b:1", sessions: []) },
                        restore: { _ in .init(state: .init(serverID: "b:1", sessions: []), failures: [], createdPaneIDs: []) }
                    ),
                    system: .init(bootID: { "boot-b" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                    mode: { .layoutAndAgents },
                    captureExtras: { $0 },
                    present: { _, _ in },
                    resumeAgents: { source, _, _, _ in (source, []) },
                    resolveHostID: { _ in hostB }
                )
                await recovery.start(periodic: false)
                hostBCoord.workspaceRecovery = recovery
                hostBCoord.workspaceRecoveryReady = true
                hostBCoord.workspaceRoomStore.onNotesReconcileStateChanged = { [weak hostBCoord] in
                    hostBCoord?.refreshResourceRooms()
                }
                hostBCoord.workspaceRoomStore.configureSource(
                    .relayAccount(
                        accountID: "acct-hosted",
                        auth: RelayRoomsAuthContext(server: "https://relay.example.com", expectedAccountID: "acct-hosted")
                    )
                )
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                let panes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(panes)

                let scope = RoomNoteScope(hostID: nil, roomID: promotedSessionID)
                _ = try hostBCoord.agentNotes.save("Hosted promoted note", id: nil, for: scope)
                await hostBCoord.agentNotes.flushPersistence()

                // 1. Pre-WS window: Host A sends `.pinPromotionSource` for same account key before committing on Relay.
                let pinReply = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: promotedSessionID,
                        operation: .pinPromotionSource(sourceKey: accountKey),
                        workspaceSourceKey: accountKey
                    ),
                    senderID: "pair-a"
                )
                #expect(pinReply == .promotionPin(created: true))

                // 1b. Unrelated Room edit bumps revision 1 -> 2 BEFORE promotedSessionID arrives,
                // and last pane exits on Host B: guard MUST NOT retire early and Notes MUST survive (#11)!
                listPhase.setValue(2)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                hasLivePanes.setValue(false)
                let emptyPanes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(emptyPanes)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: accountKey))
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["Hosted promoted note"])

                // 2. Relay WS sends revision hint 3 and rev 3 refresh suspends while still 0 panes!
                listPhase.setValue(3)
                hostBCoord.workspaceRoomStore.handleRevisionHint(3)
                for await _ in refresh3Entered.stream {
                    break
                }
                #expect(!hostBCoord.workspaceRoomStore.isAuthoritativeForNotesReconcile)
                hostBCoord.refreshResourceRooms()
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["Hosted promoted note"])

                // 3. Release rev 3 refresh containing promoted Room -> Notes STILL survive and landing is recorded!
                releaseRefresh3.continuation.finish()
                let deadline = ContinuousClock.now + .seconds(2)
                while !hostBCoord.workspaceRoomStore.isAuthoritativeForNotesReconcile && ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["Hosted promoted note"])
                let promotedKey = AppCoordinator.SameSourcePromotionKey(sourceKey: accountKey, roomID: promotedSessionID)
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[promotedKey]?.landed == true)

                // 4. Preserved path: real Room deletion (rev 4) prunes BOTH the Notes and the activeKey pin cleanly!
                listPhase.setValue(4)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: scope).isEmpty)
                #expect(!hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: accountKey))

                // 5. Committed Room + B goes offline & misses push > 120s TTL: MUST NOT expire on stale
                // online snapshot; after reconnect fresh refresh lands, Room & Notes survive (#11 #3)!
                _ = try hostBCoord.agentNotes.save("Committed offline note", id: nil, for: scope)
                _ = try await hostBCoord.agentNotes.pinExternalWorkspaceSource(accountKey, pinID: UUID(), for: scope)
                hostBCoord.sameSourcePromotedNoteObservedAt[promotedKey] = AppCoordinator.SameSourcePromotionObservation(
                    sourceKey: accountKey,
                    observedAt: currentDate.value
                )
                listPhase.setValue(5) // Relay offline!
                let protectionTTL = AppCoordinator.sameSourcePromotedNoteProtectionTTL
                currentDate.withValue { $0 = $0.addingTimeInterval(protectionTTL + 5) }
                hostBCoord.refreshResourceRooms()
                let offlineVerifyDeadline = ContinuousClock.now + .seconds(2)
                while !hostBCoord.inFlightSameSourcePinVerifications.isEmpty && ContinuousClock.now < offlineVerifyDeadline {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["Committed offline note"])
                #expect(hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: accountKey))
                // Reconnect and fresh refresh returns the committed Room -> Notes survive & landing is confirmed!
                listPhase.setValue(6)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["Committed offline note"])
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[promotedKey]?.landed == true)

                // 6. Truly abandoned same-source pin expires ONLY AFTER TTL + fresh authoritative query confirms absent!
                let abandonedID = UUID()
                let abandonedKey = AppCoordinator.SameSourcePromotionKey(sourceKey: accountKey, roomID: abandonedID)
                let abandonedScope = RoomNoteScope(hostID: nil, roomID: abandonedID)
                _ = try hostBCoord.agentNotes.save("Abandoned note", id: nil, for: abandonedScope)
                _ = try await hostBCoord.agentNotes.pinExternalWorkspaceSource(accountKey, pinID: UUID(), for: abandonedScope)
                hostBCoord.sameSourcePromotedNoteObservedAt[abandonedKey] = AppCoordinator.SameSourcePromotionObservation(
                    sourceKey: accountKey,
                    observedAt: currentDate.value
                )
                hostBCoord.refreshResourceRooms()
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: abandonedScope).map(\.text) == ["Abandoned note"])
                listPhase.setValue(4) // Authoritative Relay returns snapshot WITHOUT abandonedID
                currentDate.withValue { $0 = $0.addingTimeInterval(protectionTTL + 5) }
                hostBCoord.refreshResourceRooms()
                let abandonedDeadline = ContinuousClock.now + .seconds(2)
                while
                    (!hostBCoord.inFlightSameSourcePinVerifications.isEmpty || !hostBCoord.agentNotes.notes(for: abandonedScope).isEmpty)
                    && ContinuousClock.now < abandonedDeadline {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                await hostBCoord.agentNotes.flushPersistence()
                #expect(!hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: abandonedScope, matching: accountKey))
                #expect(hostBCoord.agentNotes.notes(for: abandonedScope).isEmpty)
            }
        }

        @Test("promoteRemoteSessionWithProtectedNotes rolls back newly created pin on limitExceeded or Primary switch, and preserves pre-existing pins or unconfirmed errors (#11)")
        @MainActor
        func remotePromotionRollsBackNewlyCreatedPinOnDefinitiveFailureAndPreservesExistingPin() async throws {
            let hostA = UUID()
            let hostB = UUID()
            let hostC = UUID()
            let sessionID = UUID()
            let paneID = UUID()
            let mode = LockIsolated("limitExceeded")
            let unpinnedReceipts = LockIsolated<[AppCoordinator.RemotePromotionPinReceipt]>([])
            let hostCCreateCount = LockIsolated(0)

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .inMemory()
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.workspaceRoomStore.configureTransports(
                    localHost: WorkspaceRoomHostTransport { request in
                        if request.expectedHostID == hostC {
                            hostCCreateCount.withValue { $0 += 1 }
                        }
                        switch mode.value {
                        case "limitExceeded":
                            throw WorkspaceRoomError(code: .limitExceeded, message: "Room limit reached.")
                        case "offline":
                            throw WorkspaceRoomError(code: .offline, message: "Network timeout.")
                        default:
                            return WorkspaceRoomsResponse(
                                hostID: hostA,
                                snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: [])
                            )
                        }
                    },
                    remoteHostProvider: nil
                )
                coordinator.workspaceRoomStore.configureSource(.localHost(hostID: hostA))

                // Case A: Newly created pin + definitive `.limitExceeded` -> rolls back pin!
                mode.setValue("limitExceeded")
                unpinnedReceipts.setValue([])
                await #expect(throws: WorkspaceRoomError.self) {
                    _ = try await coordinator.promoteRemoteSessionWithProtectedNotes(
                        pairID: "pair-b",
                        sessionID: sessionID,
                        hostID: hostB,
                        name: "B",
                        sessionPaneIDs: [paneID],
                        pinOverride: { pairID, roomID, sourceKey in
                            .init(pairID: pairID, roomID: roomID, sourceKey: sourceKey, didCreatePin: true)
                        },
                        unpinOverride: { receipt in
                            unpinnedReceipts.withValue { $0.append(receipt) }
                        }
                    )
                }
                #expect(unpinnedReceipts.value.count == 1)
                #expect(unpinnedReceipts.value.first?.sourceKey == "local:\(hostA.uuidString)")

                // Case B: Primary switches from A to C while remote pin awaits -> throws `.conflict`,
                // zero calls to C, and rolls back A's newly created pin on B!
                mode.setValue("ok")
                unpinnedReceipts.setValue([])
                hostCCreateCount.setValue(0)
                await #expect(throws: WorkspaceRoomError.self) {
                    _ = try await coordinator.promoteRemoteSessionWithProtectedNotes(
                        pairID: "pair-b",
                        sessionID: sessionID,
                        hostID: hostB,
                        name: "B",
                        sessionPaneIDs: [paneID],
                        pinOverride: { pairID, roomID, sourceKey in
                            coordinator.workspaceRoomStore.configureSource(.localHost(hostID: hostC))
                            return .init(pairID: pairID, roomID: roomID, sourceKey: sourceKey, didCreatePin: true)
                        },
                        unpinOverride: { receipt in
                            unpinnedReceipts.withValue { $0.append(receipt) }
                        }
                    )
                }
                #expect(hostCCreateCount.value == 0)
                #expect(unpinnedReceipts.value.count == 1)
                #expect(unpinnedReceipts.value.first?.sourceKey == "local:\(hostA.uuidString)")

                // Case C: Ambiguous `.offline` error -> MUST NOT roll back pin!
                coordinator.workspaceRoomStore.configureSource(.localHost(hostID: hostA))
                mode.setValue("offline")
                unpinnedReceipts.setValue([])
                await #expect(throws: WorkspaceRoomError.self) {
                    _ = try await coordinator.promoteRemoteSessionWithProtectedNotes(
                        pairID: "pair-b",
                        sessionID: sessionID,
                        hostID: hostB,
                        name: "B",
                        sessionPaneIDs: [paneID],
                        pinOverride: { pairID, roomID, sourceKey in
                            .init(pairID: pairID, roomID: roomID, sourceKey: sourceKey, didCreatePin: true)
                        },
                        unpinOverride: { receipt in
                            unpinnedReceipts.withValue { $0.append(receipt) }
                        }
                    )
                }
                #expect(unpinnedReceipts.value.isEmpty)

                // Case D: Pre-existing pin (`didCreatePin == false`) + definitive `.limitExceeded` -> MUST NOT remove pre-existing pin!
                mode.setValue("limitExceeded")
                unpinnedReceipts.setValue([])
                await #expect(throws: WorkspaceRoomError.self) {
                    _ = try await coordinator.promoteRemoteSessionWithProtectedNotes(
                        pairID: "pair-b",
                        sessionID: sessionID,
                        hostID: hostB,
                        name: "B",
                        sessionPaneIDs: [paneID],
                        pinOverride: { pairID, roomID, sourceKey in
                            .init(pairID: pairID, roomID: roomID, sourceKey: sourceKey, didCreatePin: false)
                        },
                        unpinOverride: { receipt in
                            unpinnedReceipts.withValue { $0.append(receipt) }
                        }
                    )
                }
                #expect(unpinnedReceipts.value.isEmpty)

                // Case E: Source switches AFTER server already committed `create` -> throws `.unavailable`
                // (NOT `.conflict`), so `unpinOverride` MUST NOT be called for the already-created Room (#11)!
                let postCommitEntered = AsyncStream<Void>.makeStream()
                let releasePostCommit = AsyncStream<Void>.makeStream()
                defer {
                    postCommitEntered.continuation.finish()
                    releasePostCommit.continuation.finish()
                }
                coordinator.workspaceRoomStore.configureTransports(
                    localHost: WorkspaceRoomHostTransport { _ in
                        postCommitEntered.continuation.yield()
                        for await _ in releasePostCommit.stream {
                            break
                        }
                        let created = WorkspaceRoom(id: sessionID, name: "B", notesHostID: hostB, members: [])
                        return WorkspaceRoomsResponse(
                            hostID: hostA,
                            snapshot: WorkspaceRoomsSnapshot(revision: 2, rooms: [created]),
                            room: created
                        )
                    },
                    remoteHostProvider: nil
                )
                coordinator.workspaceRoomStore.configureSource(.localHost(hostID: hostA))
                unpinnedReceipts.setValue([])
                let postCommitTask = Task { @MainActor in
                    try await coordinator.promoteRemoteSessionWithProtectedNotes(
                        pairID: "pair-b",
                        sessionID: sessionID,
                        hostID: hostB,
                        name: "B",
                        sessionPaneIDs: [paneID],
                        pinOverride: { pairID, roomID, sourceKey in
                            .init(pairID: pairID, roomID: roomID, sourceKey: sourceKey, didCreatePin: true)
                        },
                        unpinOverride: { receipt in
                            unpinnedReceipts.withValue { $0.append(receipt) }
                        }
                    )
                }
                for await _ in postCommitEntered.stream {
                    break
                }
                coordinator.workspaceRoomStore.configureSource(.localHost(hostID: hostC))
                releasePostCommit.continuation.finish()
                do {
                    _ = try await postCommitTask.value
                    Issue.record("Expected post-commit source switch error")
                } catch let error as WorkspaceRoomError {
                    #expect(error.code == .unavailable)
                }
                #expect(unpinnedReceipts.value.isEmpty)
            }
        }

        @Test("Multi-Primary external Notes pins keep independent owners intact across failed promotion rollback and restart (#11)")
        @MainActor
        func multiPrimaryExternalPromotionPinsPreserveExistingOwners() async throws {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-multi-pin-notes-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let notesFile = tempDir.appendingPathComponent("agent-notes.json")

            let hostAKey = "local:\(UUID().uuidString)"
            let hostBKey = "local:\(UUID().uuidString)"
            let hostCKey = "local:\(UUID().uuidString)"
            let sessionID = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: sessionID)

            try await withDependencies {
                $0.date = .constant(Date(timeIntervalSince1970: 1_760_000_000))
                $0[PreferencesService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .fileBacked(url: notesFile)
            } operation: {
                let store = AgentNotesStore(loadsAsynchronously: false)
                _ = try store.save("Multi-host shared note", id: nil, for: scope)
                await store.flushPersistence()

                // Primary A pins session S; Primary C also pins S then fails and rolls back C's pin.
                #expect(try await store.pinExternalWorkspaceSource(hostAKey, for: scope))
                #expect(try await store.pinExternalWorkspaceSource(hostCKey, for: scope))
                #expect(!(try await store.pinExternalWorkspaceSource(hostAKey, for: scope)))
                try await store.unpinExternalWorkspaceSource(hostCKey, for: scope)

                // Reconcile on Host B after last pane exits: Primary A's pin & Notes MUST survive!
                store.reconcile(
                    hostID: nil,
                    livePanes: [],
                    resourceRoomIDs: [],
                    workspaceRoomIDs: [],
                    workspaceSourceKey: hostBKey,
                    allowPruning: true
                )
                await store.flushPersistence()

                #expect(store.notes(for: scope).map(\.text) == ["Multi-host shared note"])
                #expect(store.hasExternalPromotedWorkspaceSource(for: scope, matching: hostAKey))
                #expect(!store.hasExternalPromotedWorkspaceSource(for: scope, matching: hostCKey))

                // Cold reload from disk verifies array-encoded pins persist cleanly.
                let reloaded = AgentNotesStore(loadsAsynchronously: false)
                #expect(reloaded.notes(for: scope).map(\.text) == ["Multi-host shared note"])
                #expect(reloaded.hasExternalPromotedWorkspaceSource(for: scope, matching: hostAKey))
                #expect(!reloaded.hasExternalPromotedWorkspaceSource(for: scope, matching: hostCKey))

                // Backward compatibility: legacy single-key `externalPromotedSourceKey` JSON still decodes.
                let legacyJSON = """
                {"version":2,"collections":[{"scope":{"roomID":"\(sessionID.uuidString)"},"notes":[],"externalPromotedSourceKey":"\(hostAKey)"}]}
                """
                try Data(legacyJSON.utf8).write(to: notesFile, options: .atomic)
                let legacyLoaded = AgentNotesStore(loadsAsynchronously: false)
                #expect(legacyLoaded.hasExternalPromotedWorkspaceSource(for: scope, matching: hostAKey))
            }
        }

        @Test("Disconnected rollback unpin queues persistently and clears remote pin on reconnect, while later promotion clears queued unpin (#11)")
        @MainActor
        func disconnectedRollbackUnpinQueuesAndDrainsOnReconnect() async throws {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-unpin-drain-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let hostA = UUID()
            let hostB = UUID()
            let sessionID = UUID()
            let paneID = UUID()
            let sourceKeyA = "local:\(hostA.uuidString)"
            let liveIdentity = WorkspacePaneIdentity(serverID: "b:1", sessionID: sessionID, windowID: UUID(), paneID: paneID)
            let liveLine = makeTmuxListPanesLine(
                paneID: "%1",
                sessionName: "work",
                windowID: "@1",
                command: "zsh",
                currentPath: "/tmp/work",
                directoryPath: "/tmp/work",
                identity: liveIdentity
            )
            let hasLivePanes = LockIsolated(true)
            let allowCreate = LockIsolated(false)

            try await withDependencies {
                $0.date = .constant(Date(timeIntervalSince1970: 1_760_000_000))
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .inMemory()
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args.contains("list-panes") {
                        if hasLivePanes.value {
                            return ProcessResult(exitCode: 0, stdout: Data((liveLine + "\n").utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no server running\n".utf8))
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let hostACoord = AppCoordinator()
                hostACoord.workspaceRoomStore.configureCacheDirectory(tempDir)
                hostACoord.workspaceRoomStore.configureTransports(
                    localHost: WorkspaceRoomHostTransport { _ in
                        guard allowCreate.value else {
                            throw WorkspaceRoomError(code: .limitExceeded, message: "Room limit reached.")
                        }
                        let created = WorkspaceRoom(id: sessionID, name: "work", notesHostID: hostB, members: [])
                        return WorkspaceRoomsResponse(
                            hostID: hostA,
                            snapshot: WorkspaceRoomsSnapshot(revision: 2, rooms: [created]),
                            room: created
                        )
                    },
                    remoteHostProvider: nil
                )
                hostACoord.workspaceRoomStore.configureSource(.localHost(hostID: hostA))

                let hostBCoord = AppCoordinator()
                await hostBCoord.agentNotes.ensureLoaded()
                let recoveryB = WorkspaceRecoveryController(
                    store: .inMemory(),
                    tmux: WorkspaceTmuxClient(
                        capture: { .init(serverID: "b:1", sessions: []) },
                        restore: { _ in .init(state: .init(serverID: "b:1", sessions: []), failures: [], createdPaneIDs: []) }
                    ),
                    system: .init(bootID: { "boot-b" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                    mode: { .layoutAndAgents },
                    captureExtras: { $0 },
                    present: { _, _ in },
                    resumeAgents: { source, _, _, _ in (source, []) },
                    resolveHostID: { _ in hostB }
                )
                await recoveryB.start(periodic: false)
                hostBCoord.workspaceRecovery = recoveryB
                hostBCoord.workspaceRecoveryReady = true
                hostBCoord.workspaceRoomStore.configureTransports(
                    localHost: WorkspaceRoomHostTransport { _ in
                        WorkspaceRoomsResponse(hostID: hostB, snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: []))
                    },
                    remoteHostProvider: nil
                )
                hostBCoord.workspaceRoomStore.configureSource(.localHost(hostID: hostB))
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                let panes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(panes)

                let scope = RoomNoteScope(hostID: nil, roomID: sessionID)
                _ = try hostBCoord.agentNotes.save("Provisional note", id: nil, for: scope)
                await hostBCoord.agentNotes.flushPersistence()

                // 1. Device 1 pins Host B with pinID1, then promotion fails definitively while B is disconnected -> rollback unpin is queued!
                let pinID1 = UUID()
                await #expect(throws: WorkspaceRoomError.self) {
                    _ = try await hostACoord.promoteRemoteSessionWithProtectedNotes(
                        pairID: "pair-b",
                        sessionID: sessionID,
                        hostID: hostB,
                        name: "work",
                        sessionPaneIDs: [paneID],
                        pinOverride: { pairID, roomID, sourceKey in
                            let reply = try await hostBCoord.handleRoomNotes(
                                ManageRoomNotes(
                                    roomID: roomID,
                                    operation: .pinPromotionSource(sourceKey: sourceKey, pinID: pinID1),
                                    workspaceSourceKey: sourceKey
                                ),
                                senderID: "pair-iphone"
                            )
                            let created = if case let .promotionPin(value) = reply { value } else { false }
                            return .init(pairID: pairID, roomID: roomID, sourceKey: sourceKey, pinID: pinID1, didCreatePin: created)
                        }
                    )
                }
                #expect(hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: sourceKeyA))
                #expect(hostACoord.workspaceRoomStore.pendingRemoteNoteUnpins(forPairID: "pair-b") == [
                    PendingRemoteNoteUnpin(pairID: "pair-b", roomID: sessionID, sourceKey: sourceKeyA, pinID: pinID1),
                ])

                // 2. Round 8 #7: A second consecutive failed promotion on the same device with a fresh
                // pinID2 MUST NOT discard pinID1's queued rollback, and both pinIDs drain cleanly!
                let pinID2 = UUID()
                await #expect(throws: WorkspaceRoomError.self) {
                    _ = try await hostACoord.promoteRemoteSessionWithProtectedNotes(
                        pairID: "pair-b",
                        sessionID: sessionID,
                        hostID: hostB,
                        name: "work",
                        sessionPaneIDs: [paneID],
                        pinOverride: { pairID, roomID, sourceKey in
                            let reply = try await hostBCoord.handleRoomNotes(
                                ManageRoomNotes(
                                    roomID: roomID,
                                    operation: .pinPromotionSource(sourceKey: sourceKey, pinID: pinID2),
                                    workspaceSourceKey: sourceKey
                                ),
                                senderID: "pair-iphone"
                            )
                            let created = if case let .promotionPin(value) = reply { value } else { false }
                            #expect(created)
                            return .init(pairID: pairID, roomID: roomID, sourceKey: sourceKey, pinID: pinID2, didCreatePin: created)
                        }
                    )
                }
                #expect(hostACoord.workspaceRoomStore.pendingRemoteNoteUnpins(forPairID: "pair-b") == [
                    PendingRemoteNoteUnpin(pairID: "pair-b", roomID: sessionID, sourceKey: sourceKeyA, pinID: pinID1),
                    PendingRemoteNoteUnpin(pairID: "pair-b", roomID: sessionID, sourceKey: sourceKeyA, pinID: pinID2),
                ])

                // 3. Round 8 #1: Before Device 1 drains, another device (Mac A) promotes the SAME session
                // with pinID3 and succeeds! When Device 1 reconnects and drains pinID1 & pinID2, ONLY
                // pinID1 & pinID2 are removed — Mac A's pinID3 and Notes MUST SURVIVE last-pane exit!
                let pinID3 = UUID()
                let macPinReply = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: sessionID,
                        operation: .pinPromotionSource(sourceKey: sourceKeyA, pinID: pinID3),
                        workspaceSourceKey: sourceKeyA
                    ),
                    senderID: "pair-mac-a"
                )
                #expect(macPinReply == .promotionPin(created: true))

                await hostACoord.drainPendingRemoteNoteUnpins(forPairID: "pair-b") { entry in
                    (try? await hostBCoord.handleRoomNotes(
                        ManageRoomNotes(
                            roomID: entry.roomID,
                            operation: .unpinPromotionSource(sourceKey: entry.sourceKey, pinID: entry.pinID),
                            workspaceSourceKey: entry.sourceKey
                        ),
                        senderID: "pair-iphone"
                    )) != nil
                }
                #expect(hostACoord.workspaceRoomStore.pendingRemoteNoteUnpins(forPairID: "pair-b").isEmpty)
                #expect(hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: sourceKeyA))

                hasLivePanes.setValue(false)
                let emptyPanes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(emptyPanes)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["Provisional note"])

                // Preserved path: explicitly unpinning pinID3 removes the last pin and prunes the note cleanly!
                _ = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: sessionID,
                        operation: .unpinPromotionSource(sourceKey: sourceKeyA, pinID: pinID3),
                        workspaceSourceKey: sourceKeyA
                    ),
                    senderID: "pair-mac-a"
                )
                await hostBCoord.agentNotes.flushPersistence()
                #expect(!hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: sourceKeyA))
                #expect(hostBCoord.agentNotes.notes(for: scope).isEmpty)
                _ = allowCreate.value
            }
        }

        @Test("Same-source promotion pin survives account switch X -> Y -> X before X snapshot arrives, and local hosted promotion protects Notes while create is in flight (#11 #2/#4)")
        @MainActor
        func sameSourcePinSurvivesAccountSwitchAndLocalPromotionProtectsInFlight() async throws {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-same-source-switch-local-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let notesFile = tempDir.appendingPathComponent("agent-notes.json")

            let hostB = UUID()
            let sessionSwitchID = UUID()
            let sessionLocalID = UUID()
            let paneSwitchID = UUID()
            let paneLocalID = UUID()
            let switchLine = makeTmuxListPanesLine(
                paneID: "%1",
                sessionName: "switch-work",
                windowID: "@1",
                command: "zsh",
                currentPath: "/tmp/switch",
                directoryPath: "/tmp/switch",
                identity: WorkspacePaneIdentity(serverID: "b:1", sessionID: sessionSwitchID, windowID: UUID(), paneID: paneSwitchID)
            )
            let localLine = makeTmuxListPanesLine(
                paneID: "%2",
                sessionName: "local-work",
                windowID: "@2",
                command: "zsh",
                currentPath: "/tmp/local",
                directoryPath: "/tmp/local",
                identity: WorkspacePaneIdentity(serverID: "b:1", sessionID: sessionLocalID, windowID: UUID(), paneID: paneLocalID)
            )
            let liveLines = LockIsolated<[String]>([switchLine, localLine])
            let accountXRooms = LockIsolated<[WorkspaceRoom]>([])
            let accountXRev = LockIsolated(1)
            let createEntered = AsyncStream<Void>.makeStream()
            let releaseCreate = AsyncStream<Void>.makeStream()
            defer {
                createEntered.continuation.finish()
                releaseCreate.continuation.finish()
            }

            try await withDependencies {
                $0.date = .constant(Date(timeIntervalSince1970: 1_760_000_000))
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .fileBacked(url: notesFile)
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args.contains("list-panes") {
                        let lines = liveLines.value
                        if lines.isEmpty {
                            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no server running\n".utf8))
                        }
                        return ProcessResult(exitCode: 0, stdout: Data((lines.joined(separator: "\n") + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[RelayRoomsClient.self].list = { auth in
                    if auth.expectedAccountID == "acct-Y" {
                        return WorkspaceRoomsSnapshot(accountID: "acct-Y", revision: 1, rooms: [])
                    }
                    return WorkspaceRoomsSnapshot(accountID: "acct-X", revision: accountXRev.value, rooms: accountXRooms.value)
                }
                $0[RelayRoomsClient.self].create = { request, _ in
                    createEntered.continuation.yield()
                    for await _ in releaseCreate.stream {
                        break
                    }
                    let created = WorkspaceRoom(
                        id: request.id ?? UUID(),
                        name: request.name,
                        notesHostID: request.notesHostID,
                        members: []
                    )
                    accountXRooms.withValue { $0.append(created) }
                    let rev = accountXRev.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    return WorkspaceRoomsResponse(
                        snapshot: WorkspaceRoomsSnapshot(accountID: "acct-X", revision: rev, rooms: accountXRooms.value),
                        room: created
                    )
                }
            } operation: {
                let hostBCoord = AppCoordinator()
                await hostBCoord.agentNotes.ensureLoaded()
                let recovery = WorkspaceRecoveryController(
                    store: .inMemory(),
                    tmux: WorkspaceTmuxClient(
                        capture: { .init(serverID: "b:1", sessions: []) },
                        restore: { _ in .init(state: .init(serverID: "b:1", sessions: []), failures: [], createdPaneIDs: []) }
                    ),
                    system: .init(bootID: { "boot-b" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                    mode: { .layoutAndAgents },
                    captureExtras: { $0 },
                    present: { _, _ in },
                    resumeAgents: { source, _, _, _ in (source, []) },
                    resolveHostID: { _ in hostB }
                )
                await recovery.start(periodic: false)
                hostBCoord.workspaceRecovery = recovery
                hostBCoord.workspaceRecoveryReady = true
                hostBCoord.workspaceRoomStore.onNotesReconcileStateChanged = { [weak hostBCoord] in
                    hostBCoord?.refreshResourceRooms()
                }
                hostBCoord.workspaceRoomStore.configureSource(
                    .relayAccount(
                        accountID: "acct-X",
                        auth: RelayRoomsAuthContext(server: "https://relay.example.com", expectedAccountID: "acct-X")
                    )
                )
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                let initialPanes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(initialPanes)

                let switchScope = RoomNoteScope(hostID: nil, roomID: sessionSwitchID)
                let localScope = RoomNoteScope(hostID: nil, roomID: sessionLocalID)
                _ = try hostBCoord.agentNotes.save("Account X switch note", id: nil, for: switchScope)
                _ = try hostBCoord.agentNotes.save("Local hosted promote note", id: nil, for: localScope)
                await hostBCoord.agentNotes.flushPersistence()

                // Part A (#2): Pin sessionSwitchID under account X, then switch Host B to account Y
                // BEFORE X's snapshot arrives, and let sessionSwitchID's last pane exit!
                let pinReply = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: sessionSwitchID,
                        operation: .pinPromotionSource(sourceKey: "relay:acct-X", pinID: UUID()),
                        workspaceSourceKey: "relay:acct-X"
                    ),
                    senderID: "pair-a"
                )
                #expect(pinReply == .promotionPin(created: true))

                hostBCoord.workspaceRoomStore.configureSource(
                    .relayAccount(
                        accountID: "acct-Y",
                        auth: RelayRoomsAuthContext(server: "https://relay.example.com", expectedAccountID: "acct-Y")
                    )
                )
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                liveLines.setValue([localLine])
                let afterSwitchExit = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(afterSwitchExit)
                await hostBCoord.agentNotes.flushPersistence()
                // Under account Y, account X's durably pinned Notes MUST NOT be pruned!
                #expect(hostBCoord.agentNotes.notes(for: switchScope).map(\.text) == ["Account X switch note"])

                // Switch back to account X with the committed Room now present -> Notes survive cleanly!
                accountXRooms.setValue([WorkspaceRoom(id: sessionSwitchID, name: "switch-work", notesHostID: hostB, members: [])])
                accountXRev.setValue(2)
                hostBCoord.workspaceRoomStore.configureSource(
                    .relayAccount(
                        accountID: "acct-X",
                        auth: RelayRoomsAuthContext(server: "https://relay.example.com", expectedAccountID: "acct-X")
                    )
                )
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: switchScope).map(\.text) == ["Account X switch note"])

                // Part B (#4): Local Mac hosted promotion suspends on Relay `create`; last pane exits
                // mid-flight -> `promoteLocalSessionWithProtectedNotes` protects Notes until create lands!
                let localPromoteTask = Task { @MainActor in
                    try await hostBCoord.promoteLocalSessionWithProtectedNotes(
                        sessionID: sessionLocalID,
                        hostID: hostB,
                        name: "local-work",
                        sessionPaneIDs: [paneLocalID]
                    )
                }
                for await _ in createEntered.stream {
                    break
                }
                liveLines.setValue([])
                let emptyPanes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(emptyPanes)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: localScope).map(\.text) == ["Local hosted promote note"])

                releaseCreate.continuation.finish()
                let createdRoom = try await localPromoteTask.value
                #expect(createdRoom.id == sessionLocalID)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: localScope).map(\.text) == ["Local hosted promote note"])
            }
        }

        @Test("Delete-then-repromote on stale snapshot preserves Notes across delayed delete and prunes cleanly after real deletion (#11 #1)")
        @MainActor
        func repromotionWithStaleRoomSnapshotSurvivesDelayedDeleteAndPrunesAfterRealDelete() async throws {
            let hostB = UUID()
            let sessionID = UUID()
            let accountKey = "relay:acct-repromote"
            let tOld = Date(timeIntervalSince1970: 1_760_000_000)
            let tNew = Date(timeIntervalSince1970: 1_760_000_060)
            let liveIdentity = WorkspacePaneIdentity(serverID: "b:1", sessionID: sessionID, windowID: UUID(), paneID: UUID())
            let liveLine = makeTmuxListPanesLine(
                paneID: "%1",
                sessionName: "repromote-work",
                windowID: "@1",
                command: "zsh",
                currentPath: "/tmp/work",
                directoryPath: "/tmp/work",
                identity: liveIdentity
            )
            let hasLivePanes = LockIsolated(true)
            let phase = LockIsolated(1)

            try await withDependencies {
                $0.date = .constant(tOld)
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .inMemory()
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args.contains("list-panes") {
                        if hasLivePanes.value {
                            return ProcessResult(exitCode: 0, stdout: Data((liveLine + "\n").utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no server running\n".utf8))
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[RelayRoomsClient.self].list = { _ in
                    switch phase.value {
                    case 1:
                        // Stale R1 containing OLD Room S (before A deleted S).
                        return WorkspaceRoomsSnapshot(
                            accountID: "acct-repromote",
                            revision: 1,
                            rooms: [WorkspaceRoom(id: sessionID, name: "old", notesHostID: hostB, revision: 1, createdAt: tOld, members: [])]
                        )
                    case 2:
                        // Delayed intermediate R2 still showing OLD Room S (`createdAt == tOld`).
                        return WorkspaceRoomsSnapshot(
                            accountID: "acct-repromote",
                            revision: 2,
                            rooms: [WorkspaceRoom(id: sessionID, name: "old-renamed", notesHostID: hostB, revision: 2, createdAt: tOld, members: [])]
                        )
                    case 3:
                        // Delayed delete snapshot R3 (old S removed) arriving while new promote is still in flight!
                        return WorkspaceRoomsSnapshot(accountID: "acct-repromote", revision: 3, rooms: [])
                    case 4:
                        // New re-promoted Room S lands at R4 (`createdAt == tNew`).
                        return WorkspaceRoomsSnapshot(
                            accountID: "acct-repromote",
                            revision: 4,
                            rooms: [WorkspaceRoom(id: sessionID, name: "new", notesHostID: hostB, revision: 1, createdAt: tNew, members: [])]
                        )
                    default:
                        // Real post-landing deletion at R5.
                        return WorkspaceRoomsSnapshot(accountID: "acct-repromote", revision: 5, rooms: [])
                    }
                }
            } operation: {
                let hostBCoord = AppCoordinator()
                await hostBCoord.agentNotes.ensureLoaded()
                let recovery = WorkspaceRecoveryController(
                    store: .inMemory(),
                    tmux: WorkspaceTmuxClient(
                        capture: { .init(serverID: "b:1", sessions: []) },
                        restore: { _ in .init(state: .init(serverID: "b:1", sessions: []), failures: [], createdPaneIDs: []) }
                    ),
                    system: .init(bootID: { "boot-b" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                    mode: { .layoutAndAgents },
                    captureExtras: { $0 },
                    present: { _, _ in },
                    resumeAgents: { source, _, _, _ in (source, []) },
                    resolveHostID: { _ in hostB }
                )
                await recovery.start(periodic: false)
                hostBCoord.workspaceRecovery = recovery
                hostBCoord.workspaceRecoveryReady = true
                hostBCoord.workspaceRoomStore.onNotesReconcileStateChanged = { [weak hostBCoord] in
                    hostBCoord?.refreshResourceRooms()
                }
                hostBCoord.workspaceRoomStore.configureSource(
                    .relayAccount(
                        accountID: "acct-repromote",
                        auth: RelayRoomsAuthContext(server: "https://relay.example.com", expectedAccountID: "acct-repromote")
                    )
                )
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                let panes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(panes)

                let scope = RoomNoteScope(hostID: nil, roomID: sessionID)
                _ = try hostBCoord.agentNotes.save("Re-promoted note", id: nil, for: scope)
                await hostBCoord.agentNotes.flushPersistence()

                // A deleted old S and immediately re-promotes S, pinning B while B still holds stale R1!
                let pinReply = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: sessionID,
                        operation: .pinPromotionSource(sourceKey: accountKey, pinID: UUID()),
                        workspaceSourceKey: accountKey
                    ),
                    senderID: "pair-a"
                )
                #expect(pinReply == .promotionPin(created: true))
                await hostBCoord.agentNotes.flushPersistence()
                let observationKey = AppCoordinator.SameSourcePromotionKey(sourceKey: accountKey, roomID: sessionID)
                #expect(hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: accountKey))
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[observationKey]?.landed == false)

                // Delayed R2 (still old S with tOld) MUST NOT mark the new pin landed.
                phase.setValue(2)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[observationKey]?.landed == false)

                // Delayed delete R3 arrives AND last pane exits before R4 -> Notes & pin MUST SURVIVE!
                phase.setValue(3)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                hasLivePanes.setValue(false)
                let emptyPanes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(emptyPanes)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["Re-promoted note"])
                #expect(hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: accountKey))

                // New Room S lands at R4 -> landed becomes true and Notes survive!
                phase.setValue(4)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[observationKey]?.landed == true)
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["Re-promoted note"])

                // Preserved path: real deletion at R5 prunes BOTH Notes and pin cleanly!
                phase.setValue(5)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: scope).isEmpty)
                #expect(!hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: accountKey))
            }
        }

        @Test("Multi-primary authoritative takeover preserves external Notes access after switching back and prevents Host C deletion from wiping Host A (#11 #2)")
        @MainActor
        func multiPrimaryAuthorityTakeoverPreservesExternalAccessAndIndependentOwners() async throws {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-multi-takeover-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let notesFile = tempDir.appendingPathComponent("agent-notes.json")

            let hostA = UUID()
            let hostB = UUID()
            let hostC = UUID()
            let sessionID = UUID()
            let sourceKeyA = "local:\(hostA.uuidString)"
            let sourceKeyC = "local:\(hostC.uuidString)"
            let liveIdentity = WorkspacePaneIdentity(serverID: "b:1", sessionID: sessionID, windowID: UUID(), paneID: UUID())
            let liveLine = makeTmuxListPanesLine(
                paneID: "%1",
                sessionName: "shared-work",
                windowID: "@1",
                command: "zsh",
                currentPath: "/tmp/shared",
                directoryPath: "/tmp/shared",
                identity: liveIdentity
            )
            let hasLivePanes = LockIsolated(true)
            let hostCRooms = LockIsolated<[WorkspaceRoom]>([
                WorkspaceRoom(id: sessionID, name: "shared-work", notesHostID: hostB, members: []),
            ])
            let hostCRev = LockIsolated(1)

            try await withDependencies {
                $0.date = .constant(Date(timeIntervalSince1970: 1_760_000_000))
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .fileBacked(url: notesFile)
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args.contains("list-panes") {
                        if hasLivePanes.value {
                            return ProcessResult(exitCode: 0, stdout: Data((liveLine + "\n").utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no server running\n".utf8))
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let hostBCoord = AppCoordinator()
                await hostBCoord.agentNotes.ensureLoaded()
                let recovery = WorkspaceRecoveryController(
                    store: .inMemory(),
                    tmux: WorkspaceTmuxClient(
                        capture: { .init(serverID: "b:1", sessions: []) },
                        restore: { _ in .init(state: .init(serverID: "b:1", sessions: []), failures: [], createdPaneIDs: []) }
                    ),
                    system: .init(bootID: { "boot-b" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                    mode: { .layoutAndAgents },
                    captureExtras: { $0 },
                    present: { _, _ in },
                    resumeAgents: { source, _, _, _ in (source, []) },
                    resolveHostID: { _ in hostB }
                )
                await recovery.start(periodic: false)
                hostBCoord.workspaceRecovery = recovery
                hostBCoord.workspaceRecoveryReady = true
                hostBCoord.workspaceRoomStore.onNotesReconcileStateChanged = { [weak hostBCoord] in
                    hostBCoord?.refreshResourceRooms()
                }
                hostBCoord.workspaceRoomStore.configureTransports(
                    localHost: WorkspaceRoomHostTransport { _ in
                        WorkspaceRoomsResponse(hostID: hostB, snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: []))
                    },
                    remoteHostProvider: { pairID in
                        if pairID == "pair-a" {
                            return WorkspaceRoomHostTransport { _ in
                                WorkspaceRoomsResponse(
                                    hostID: hostA,
                                    snapshot: WorkspaceRoomsSnapshot(
                                        revision: 1,
                                        rooms: [WorkspaceRoom(id: sessionID, name: "shared-work", notesHostID: hostB, members: [])]
                                    )
                                )
                            }
                        }
                        if pairID == "pair-c" {
                            return WorkspaceRoomHostTransport { _ in
                                WorkspaceRoomsResponse(
                                    hostID: hostC,
                                    snapshot: WorkspaceRoomsSnapshot(revision: hostCRev.value, rooms: hostCRooms.value)
                                )
                            }
                        }
                        return nil
                    }
                )
                hostBCoord.workspaceRoomStore.configureSource(.localHost(hostID: hostB))
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                let panes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(panes)

                let scope = RoomNoteScope(hostID: nil, roomID: sessionID)
                _ = try hostBCoord.agentNotes.save("Multi-primary note", id: nil, for: scope)
                await hostBCoord.agentNotes.flushPersistence()

                // 1. Primary A pins S; then B temporarily switches Room Storage to A and syncs S.
                _ = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: sessionID,
                        operation: .pinPromotionSource(sourceKey: sourceKeyA, pinID: UUID()),
                        workspaceSourceKey: sourceKeyA
                    ),
                    senderID: "pair-a"
                )
                hostBCoord.workspaceRoomStore.configureSource(.primaryRemoteHost(pairID: "pair-a", hostID: hostA, hostName: "Host A"))
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()

                // 2. Primary C also pins S; B visits C and syncs S (C MUST NOT overwrite A's ownership).
                _ = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: sessionID,
                        operation: .pinPromotionSource(sourceKey: sourceKeyC, pinID: UUID()),
                        workspaceSourceKey: sourceKeyC
                    ),
                    senderID: "pair-c"
                )
                hostBCoord.workspaceRoomStore.configureSource(.primaryRemoteHost(pairID: "pair-c", hostID: hostC, hostName: "Host C"))
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()

                // 3. Last pane exits, and Primary C deletes S -> C's ownership is pruned, but A's pin &
                // source tag keep Notes alive!
                hasLivePanes.setValue(false)
                let emptyPanes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(emptyPanes)
                hostCRooms.setValue([])
                hostCRev.setValue(2)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["Multi-primary note"])

                // 4. B switches back to its own independent `.localHost(hostB)` -> A can STILL read S's Notes!
                hostBCoord.workspaceRoomStore.configureSource(.localHost(hostID: hostB))
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["Multi-primary note"])
                let readReply = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(roomID: sessionID, operation: .list, workspaceSourceKey: sourceKeyA),
                    senderID: "pair-a"
                )
                if case .chunk = readReply {
                    // Expected: Primary A still accesses promoted Notes without `notFound`!
                } else {
                    Issue.record("Expected Primary A to still read Notes after B switched back to localHost, got \(readReply)")
                }
            }
        }

        @Test("Lost promotion pin receipt queues idempotent per-pinID rollback so external pins never leak on timeout (#11 #4)")
        @MainActor
        func lostPinReceiptQueuesIdempotentRollbackForAttemptPinID() async throws {
            let hostA = UUID()
            let hostB = UUID()
            let sessionID = UUID()
            let sourceKeyA = "local:\(hostA.uuidString)"
            let attemptPinID = UUID()
            let otherDevicePinID = UUID()
            let liveIdentity = WorkspacePaneIdentity(serverID: "b:1", sessionID: sessionID, windowID: UUID(), paneID: UUID())
            let liveLine = makeTmuxListPanesLine(
                paneID: "%1",
                sessionName: "timeout-work",
                windowID: "@1",
                command: "zsh",
                currentPath: "/tmp/timeout",
                directoryPath: "/tmp/timeout",
                identity: liveIdentity
            )

            try await withDependencies {
                $0.date = .constant(Date(timeIntervalSince1970: 1_760_000_000))
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .inMemory()
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args.contains("list-panes") {
                        return ProcessResult(exitCode: 0, stdout: Data((liveLine + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let hostBCoord = AppCoordinator()
                await hostBCoord.agentNotes.ensureLoaded()
                let recoveryB = WorkspaceRecoveryController(
                    store: .inMemory(),
                    tmux: WorkspaceTmuxClient(
                        capture: { .init(serverID: "b:1", sessions: []) },
                        restore: { _ in .init(state: .init(serverID: "b:1", sessions: []), failures: [], createdPaneIDs: []) }
                    ),
                    system: .init(bootID: { "boot-b" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                    mode: { .layoutAndAgents },
                    captureExtras: { $0 },
                    present: { _, _ in },
                    resumeAgents: { source, _, _, _ in (source, []) },
                    resolveHostID: { _ in hostB }
                )
                await recoveryB.start(periodic: false)
                hostBCoord.workspaceRecovery = recoveryB
                hostBCoord.workspaceRecoveryReady = true
                let panes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(panes)

                // Host B already has another device's pin `otherDevicePinID` on the same scope.
                let scope = RoomNoteScope(hostID: nil, roomID: sessionID)
                _ = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: sessionID,
                        operation: .pinPromotionSource(sourceKey: sourceKeyA, pinID: otherDevicePinID),
                        workspaceSourceKey: sourceKeyA
                    ),
                    senderID: "pair-other"
                )

                let hostACoord = AppCoordinator()
                let manager = try await ViewerConnectionManager()
                let e2ee = try await E2EEService()
                let connection = ViewerConnection(
                    pairedDevice: PairedHost(
                        id: "pair-b",
                        hostName: "Host B",
                        username: "dev",
                        partnerPublicKey: e2ee.publicKey.base64EncodedString(),
                        partnerPublicKeyId: e2ee.keyId
                    ),
                    e2eeService: e2ee
                )
                manager.registerConnectionForTesting(connection)
                connection.relayClient.simulateConnectedSessionStateForTesting(
                    SessionStateMessage(
                        pairId: "pair-b",
                        paneStates: [:],
                        roomNotesRevision: UUID(),
                        supportsWorkspaceRooms: true
                    )
                )
                // Simulate Host B durably persisting `attemptPinID`, then disconnecting before replying!
                connection.relayClient.testCommandHandler = { command in
                    if case let .manageRoomNotes(req) = command.command {
                        _ = try? await hostBCoord.handleRoomNotes(req, senderID: "pair-a")
                    }
                    // Returning nil / failure simulates lost reply before receipt reaches caller.
                    return CommandResponseMessage.failure(for: command.id, error: "Connection lost before receipt.")
                }
                hostACoord.viewerConnectionManager = manager
                hostACoord.workspaceRoomStore.configureSource(.localHost(hostID: hostA))

                await #expect(throws: ViewerRelayClientError.self) {
                    _ = try await hostACoord.pinRemotePromotedRoomNotes(
                        pairID: "pair-b",
                        roomID: sessionID,
                        sourceKey: sourceKeyA,
                        pinID: attemptPinID
                    )
                }
                // Lost receipt MUST enqueue rollback for `attemptPinID`!
                #expect(hostACoord.workspaceRoomStore.pendingRemoteNoteUnpins(forPairID: "pair-b") == [
                    PendingRemoteNoteUnpin(pairID: "pair-b", roomID: sessionID, sourceKey: sourceKeyA, pinID: attemptPinID),
                ])

                // On reconnect, draining removes ONLY `attemptPinID` while leaving `otherDevicePinID` intact!
                await hostACoord.drainPendingRemoteNoteUnpins(forPairID: "pair-b") { entry in
                    (try? await hostBCoord.handleRoomNotes(
                        ManageRoomNotes(
                            roomID: entry.roomID,
                            operation: .unpinPromotionSource(sourceKey: entry.sourceKey, pinID: entry.pinID),
                            workspaceSourceKey: entry.sourceKey
                        ),
                        senderID: "pair-a"
                    )) != nil
                }
                #expect(hostACoord.workspaceRoomStore.pendingRemoteNoteUnpins(forPairID: "pair-b").isEmpty)
                #expect(hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: sourceKeyA))

                // Removing `otherDevicePinID` proves `attemptPinID` really was removed (no leaked pin remains!).
                _ = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: sessionID,
                        operation: .unpinPromotionSource(sourceKey: sourceKeyA, pinID: otherDevicePinID),
                        workspaceSourceKey: sourceKeyA
                    ),
                    senderID: "pair-other"
                )
                #expect(!hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: sourceKeyA))
            }
        }

        @Test("Ordinary zero-pane unified Room source tag is never treated as an external promotion pin and prunes on delete (#11)")
        @MainActor
        func ordinaryZeroPaneWorkspaceRoomTagIsNotExternalPinAndPrunesOnDelete() async throws {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-ordinary-notes-prune-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let notesFile = tempDir.appendingPathComponent("agent-notes.json")

            let hostB = UUID()
            let roomID = UUID()
            let primaryAccountKey = "relay:acct-alpha"
            let currentRooms = LockIsolated<[WorkspaceRoom]>([
                WorkspaceRoom(id: roomID, name: "Empty Unified Room", notesHostID: hostB, members: []),
            ])
            let revisionCounter = LockIsolated(1)

            func makeHostBCoordinator() async -> AppCoordinator {
                let coordinator = AppCoordinator()
                await coordinator.agentNotes.ensureLoaded()
                let recovery = WorkspaceRecoveryController(
                    store: .inMemory(),
                    tmux: WorkspaceTmuxClient(
                        capture: { .init(serverID: "b:1", sessions: []) },
                        restore: { _ in .init(state: .init(serverID: "b:1", sessions: []), failures: [], createdPaneIDs: []) }
                    ),
                    system: .init(bootID: { "boot-b" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                    mode: { .layoutAndAgents },
                    captureExtras: { $0 },
                    present: { _, _ in },
                    resumeAgents: { source, _, _, _ in (source, []) },
                    resolveHostID: { _ in hostB }
                )
                await recovery.start(periodic: false)
                coordinator.workspaceRecovery = recovery
                coordinator.workspaceRecoveryReady = true
                coordinator.workspaceRoomStore.configureSource(
                    .relayAccount(
                        accountID: "acct-alpha",
                        auth: RelayRoomsAuthContext(server: "https://relay.example.com", expectedAccountID: "acct-alpha")
                    )
                )
                _ = await coordinator.workspaceRoomStore.refresh(forceFresh: true)
                return coordinator
            }

            try await withDependencies {
                $0.date = .constant(Date(timeIntervalSince1970: 1_760_000_000))
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .fileBacked(url: notesFile)
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
                $0[RelayRoomsClient.self].list = { _ in
                    WorkspaceRoomsSnapshot(revision: revisionCounter.value, rooms: currentRooms.value)
                }
            } operation: {
                let coordinator = await makeHostBCoordinator()
                coordinator.updateResourceRooms([])

                // Remote client opens empty Room R's Notes WITHOUT `pinExternalWorkspaceSource`.
                _ = try await coordinator.handleRoomNotes(
                    ManageRoomNotes(roomID: roomID, operation: .list, workspaceSourceKey: primaryAccountKey),
                    senderID: "pair-a"
                )
                #expect(!coordinator.agentNotes.hasExternalPromotedWorkspaceSource(for: RoomNoteScope(hostID: nil, roomID: roomID)))

                // Room R is deleted on Relay and synced to Host B.
                currentRooms.setValue([])
                revisionCounter.setValue(2)
                _ = await coordinator.workspaceRoomStore.refresh(forceFresh: true)
                coordinator.updateResourceRooms([])
                await coordinator.agentNotes.flushPersistence()

                // Stale editor write or read for deleted Room R MUST fail with notFound!
                await #expect(throws: (any Error).self) {
                    _ = try await coordinator.handleRoomNotes(
                        ManageRoomNotes(
                            roomID: roomID,
                            operation: .save(id: UUID(), text: "Phantom note", expectedText: nil),
                            workspaceSourceKey: primaryAccountKey
                        ),
                        senderID: "pair-a"
                    )
                }
                #expect(coordinator.agentNotes.notes(for: RoomNoteScope(hostID: nil, roomID: roomID)).isEmpty)
                // Also rejected if a different source key attempts access without an explicit external promotion pin.
                await #expect(throws: (any Error).self) {
                    _ = try await coordinator.handleRoomNotes(
                        ManageRoomNotes(
                            roomID: roomID,
                            operation: .list,
                            workspaceSourceKey: "local:\(UUID().uuidString)"
                        ),
                        senderID: "pair-a"
                    )
                }
            }
        }

        @Test("HostResourceRoomStore prefers directoryPath anchor over mutable currentPath for remote routing and pure-resource reuse (#8b)")
        @MainActor
        func resourceRoomDirectoryPrefersImmutableAnchorOverDriftedCwd() {
            let store = HostResourceRoomStore()
            let sessionID = UUID()
            let driftedPane = makePane(
                paneId: "%1",
                sessionName: "dirA",
                currentPath: "/tmp/dirB",
                directoryPath: "/tmp/dirA",
                sessionID: sessionID
            )
            store.update([driftedPane])
            let recorded = store.sessions.first { $0.id == sessionID }
            #expect(recorded?.directory == "/tmp/dirA")

            // After keeping Files open and closing the last terminal, HostDirectoryCoordinator
            // must NOT reuse this resource-only session for `/tmp/dirB`, while reusing it for `/tmp/dirA`.
            store.retainResources(in: [sessionID])
            store.update([])
            let dirBMatch = HostDirectoryCoordinator.matchingSingleDirectorySession(
                for: HostDirectoryPath.canonicalize("/tmp/dirB"),
                panes: [],
                resourceRooms: store.sessions
            )
            #expect(dirBMatch == nil)
            let dirAMatch = HostDirectoryCoordinator.matchingSingleDirectorySession(
                for: HostDirectoryPath.canonicalize("/tmp/dirA"),
                panes: [],
                resourceRooms: store.sessions
            )
            #expect(dirAMatch?.sessionID == sessionID)
        }

        @Test("Handoff fails closed when tmux restarts between launch and capture (#7b-1/#12a)")
        @MainActor
        func handoffFailsClosedWhenServerGenerationChangesBeforeCapture() async throws {
            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-handoff-gen-\(UUID().uuidString)", isDirectory: true)
            let dirA = tempRoot.appendingPathComponent("dir-a", isDirectory: true)
            let dirB = tempRoot.appendingPathComponent("dir-b", isDirectory: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let sourceIdentity = WorkspacePaneIdentity(
                serverID: "100:1",
                sessionID: UUID(),
                windowID: UUID(),
                paneID: UUID()
            )
            let recycledIdentity = WorkspacePaneIdentity(
                serverID: "999:2",
                sessionID: UUID(),
                windowID: UUID(),
                paneID: UUID()
            )
            let sourceLine = makeTmuxListPanesLine(
                paneID: "%0",
                sessionName: "dir-a",
                windowID: "@0",
                command: "codex",
                currentPath: dirA.path,
                directoryPath: dirA.path,
                identity: sourceIdentity
            )
            let recycledLine = makeTmuxListPanesLine(
                paneID: "%1",
                sessionName: "dir-b",
                windowID: "@1",
                command: "codex",
                currentPath: dirB.path,
                directoryPath: dirB.path,
                identity: recycledIdentity
            )

            let createdPane = LockIsolated(false)
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    let joined = args.joined(separator: " ")
                    // Before new-session: list-panes returns sourcePane on server 100:1.
                    // new-session (wrapped inside if-shell) returns pre-restart serverID 100:1 + pane %1.
                    // After new-session: list-panes / display-message simulate tmux restart (999:2) reusing %1.
                    if joined.contains("new-session") {
                        createdPane.setValue(true)
                        return ProcessResult(exitCode: 0, stdout: Data("100:1\u{1f}%1\n".utf8), stderr: Data())
                    }
                    if joined.contains("list-panes") {
                        let out = createdPane.value ? recycledLine : sourceLine
                        return ProcessResult(exitCode: 0, stdout: Data((out + "\n").utf8), stderr: Data())
                    }
                    if joined.contains("display-message") {
                        return ProcessResult(exitCode: 0, stdout: Data((recycledLine + "\n").utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let coordinator = AppCoordinator()
                _ = await coordinator.tmuxService.refreshPanes()
                let source = try #require(AgentForkSource(pane: PaneState(
                    paneId: "%0",
                    sessionName: "dir-a",
                    tmuxWindowId: "@0",
                    currentPath: dirA.path,
                    windowName: "dir-a",
                    agentSession: .init(paneId: "%0", pluginID: "codex"),
                    claudeSessionID: UUID().uuidString,
                    workspaceIdentity: sourceIdentity
                )))
                let prepared = RoomLaunchPreparation(
                    workingDirectory: dirB.path,
                    launch: LaunchCommand(command: "codex", args: [])
                )
                await #expect(throws: AgentForkError.self) {
                    _ = try await coordinator.launchHandoffTarget(
                        source: source,
                        windowName: "handoff",
                        titleOrigin: .automaticDefault,
                        prepared: prepared,
                        targetPluginID: "codex",
                        targetProviderID: nil,
                        trustLease: nil
                    )
                }
                #expect(createdPane.value)

                // Defense-in-depth: discoverHandoffTarget also rejects nil expectedWorkspacePane.
                let discovery = try await coordinator.discoverHandoffTarget(
                    paneID: "%1",
                    expectedWorkspacePane: nil,
                    targetPluginID: "codex"
                )
                #expect(discovery.instance == nil)
            }
        }

        @Test("Local start-project --room routes distinct directory to its own Directory session and keeps same-directory in room (#7a)")
        @MainActor
        func localStartProjectRoomRoutesDistinctDirectory() async throws {
            let tmuxBin = "/opt/homebrew/bin/tmux"
            guard FileManager.default.isExecutableFile(atPath: tmuxBin) else { return }
            let tempRoot = URL(fileURLWithPath: "/tmp/ctrlx-sp-\(UUID().uuidString.prefix(8))", isDirectory: true)
            let socketPath = tempRoot.appendingPathComponent("tmux.sock").path
            let dirA = tempRoot.appendingPathComponent("repo-a", isDirectory: true)
            let dirB = tempRoot.appendingPathComponent("repo-b", isDirectory: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            defer {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: tmuxBin)
                proc.arguments = ["-S", socketPath, "kill-server"]
                try? proc.run()
                proc.waitUntilExit()
                try? FileManager.default.removeItem(at: tempRoot)
            }

            try await withDependencies {
                $0[ProcessRunner.self] = .liveValue
                $0[RoomDirectoryClient.self].resolve = { $0 }
            } operation: {
                let tmux = TmuxService(tmuxPath: tmuxBin, socketPath: socketPath)
                let initial = try await tmux.createOrReuseDirectoryPane(
                    workingDirectory: dirA.path,
                    preferredBaseName: "repo-a",
                    width: 120,
                    height: 40,
                    runCommand: "/bin/cat",
                    firstWindowName: "base"
                )
                _ = await tmux.refreshPanes()

                let core = SessionLaunchTestCore(launch: .init(command: "/bin/cat"))
                // Distinct directory requested with `--room repo-a` MUST route to a separate Directory session for repo-b!
                let distinct = try await TmuxWindowCreation.createWithResolvedProvider(
                    CreateTmuxWindow(sessionName: initial.sessionName, workingDirectory: dirB.path, pluginID: "codex"),
                    core: core,
                    tmux: tmux,
                    fallbackWindowName: "codex"
                )
                #expect(distinct.routedToDirectorySession)
                #expect(distinct.sessionName != initial.sessionName)

                // Same directory requested with `--room repo-a` stays inside repo-a!
                let sameDir = try await TmuxWindowCreation.createWithResolvedProvider(
                    CreateTmuxWindow(sessionName: initial.sessionName, workingDirectory: dirA.path, pluginID: "codex"),
                    core: core,
                    tmux: tmux,
                    fallbackWindowName: "codex"
                )
                #expect(!sameDir.routedToDirectorySession)
                #expect(sameDir.sessionName == initial.sessionName)
            }
        }

        @Test("Concurrent multi-Primary promotion isolates per-source observation so Host C cannot reset Host A stale-snapshot protection (#11)")
        @MainActor
        func multiPrimaryConcurrentPromotionPreservesStaleSnapshotProtection() async throws {
            let hostA = UUID()
            let hostB = UUID()
            let hostC = UUID()
            let sessionID = UUID()
            let sourceKeyA = "local:\(hostA.uuidString)"
            let sourceKeyC = "local:\(hostC.uuidString)"
            let tOld = Date(timeIntervalSince1970: 1_760_000_000)
            let tNew = Date(timeIntervalSince1970: 1_760_000_500)
            let liveIdentity = WorkspacePaneIdentity(serverID: "b:1", sessionID: sessionID, windowID: UUID(), paneID: UUID())
            let liveLine = makeTmuxListPanesLine(
                paneID: "%1",
                sessionName: "shared-repromote",
                windowID: "@1",
                command: "zsh",
                currentPath: "/tmp/shared-repromote",
                directoryPath: "/tmp/shared-repromote",
                identity: liveIdentity
            )
            let hasLivePanes = LockIsolated(true)
            let phaseA = LockIsolated(1)

            try await withDependencies {
                $0.date = .constant(tOld)
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .inMemory()
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args.contains("list-panes") {
                        if hasLivePanes.value {
                            return ProcessResult(exitCode: 0, stdout: Data((liveLine + "\n").utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no server running\n".utf8))
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let hostBCoord = AppCoordinator()
                await hostBCoord.agentNotes.ensureLoaded()
                let recovery = WorkspaceRecoveryController(
                    store: .inMemory(),
                    tmux: WorkspaceTmuxClient(
                        capture: { .init(serverID: "b:1", sessions: []) },
                        restore: { _ in .init(state: .init(serverID: "b:1", sessions: []), failures: [], createdPaneIDs: []) }
                    ),
                    system: .init(bootID: { "boot-b" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                    mode: { .layoutAndAgents },
                    captureExtras: { $0 },
                    present: { _, _ in },
                    resumeAgents: { source, _, _, _ in (source, []) },
                    resolveHostID: { _ in hostB }
                )
                await recovery.start(periodic: false)
                hostBCoord.workspaceRecovery = recovery
                hostBCoord.workspaceRecoveryReady = true
                hostBCoord.workspaceRoomStore.onNotesReconcileStateChanged = { [weak hostBCoord] in
                    hostBCoord?.refreshResourceRooms()
                }
                hostBCoord.workspaceRoomStore.configureTransports(
                    localHost: nil,
                    remoteHostProvider: { pairID in
                        guard pairID == "pair-a" else { return nil }
                        return WorkspaceRoomHostTransport { _ in
                            switch phaseA.value {
                            case 1:
                                // Stale R1 containing old Room S (tOld).
                                WorkspaceRoomsResponse(
                                    hostID: hostA,
                                    snapshot: WorkspaceRoomsSnapshot(
                                        revision: 2,
                                        rooms: [WorkspaceRoom(id: sessionID, name: "S", notesHostID: hostB, revision: 2, createdAt: tOld, members: [])]
                                    )
                                )
                            case 2:
                                // Delayed delete R2 arriving before A's new Room S commits.
                                WorkspaceRoomsResponse(
                                    hostID: hostA,
                                    snapshot: WorkspaceRoomsSnapshot(revision: 3, rooms: [])
                                )
                            case 3:
                                // New Room S landed on A (tNew).
                                WorkspaceRoomsResponse(
                                    hostID: hostA,
                                    snapshot: WorkspaceRoomsSnapshot(
                                        revision: 4,
                                        rooms: [WorkspaceRoom(id: sessionID, name: "S", notesHostID: hostB, revision: 1, createdAt: tNew, members: [])]
                                    )
                                )
                            default:
                                // Genuine deletion after landing.
                                WorkspaceRoomsResponse(
                                    hostID: hostA,
                                    snapshot: WorkspaceRoomsSnapshot(revision: 5, rooms: [])
                                )
                            }
                        }
                    }
                )
                hostBCoord.workspaceRoomStore.configureSource(.primaryRemoteHost(pairID: "pair-a", hostID: hostA, hostName: "Host A"))
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                let panes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(panes)

                let scope = RoomNoteScope(hostID: nil, roomID: sessionID)
                _ = try hostBCoord.agentNotes.save("Host A concurrent note", id: nil, for: scope)
                await hostBCoord.agentNotes.flushPersistence()

                let keyA = AppCoordinator.SameSourcePromotionKey(sourceKey: sourceKeyA, roomID: sessionID)
                let keyC = AppCoordinator.SameSourcePromotionKey(sourceKey: sourceKeyC, roomID: sessionID)
                let pinA = UUID()
                let pinC = UUID()

                // 1. A deletes old S and re-promotes S while B still holds stale R1.
                _ = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: sessionID,
                        operation: .pinPromotionSource(sourceKey: sourceKeyA, pinID: pinA),
                        workspaceSourceKey: sourceKeyA
                    ),
                    senderID: "pair-a"
                )
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[keyA]?.landed == false)
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[keyA]?.supersededCreatedAt == tOld)

                // 2. Host C concurrently pins S -> MUST NOT overwrite or reset A's observation!
                _ = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: sessionID,
                        operation: .pinPromotionSource(sourceKey: sourceKeyC, pinID: pinC),
                        workspaceSourceKey: sourceKeyC
                    ),
                    senderID: "pair-c"
                )
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[keyA]?.landed == false)
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[keyA]?.supersededCreatedAt == tOld)
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[keyC] != nil)

                // 3. Host C fails and rolls back its pin; A's delayed delete R2 arrives and last pane exits.
                _ = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: sessionID,
                        operation: .unpinPromotionSource(sourceKey: sourceKeyC, pinID: pinC),
                        workspaceSourceKey: sourceKeyC
                    ),
                    senderID: "pair-c"
                )
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[keyC] == nil)
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[keyA]?.landed == false)

                phaseA.setValue(2)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                hasLivePanes.setValue(false)
                let emptyPanes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(emptyPanes)
                await hostBCoord.agentNotes.flushPersistence()

                // A's pin and Notes MUST survive!
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["Host A concurrent note"])
                #expect(hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: sourceKeyA))

                // 4. A's new Room S lands -> landed becomes true and Notes survive.
                phaseA.setValue(3)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[keyA]?.landed == true)
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["Host A concurrent note"])

                // 5. Preserved path: genuine post-landing deletion prunes Notes and A's pin cleanly.
                phaseA.setValue(4)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: scope).isEmpty)
                #expect(!hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: sourceKeyA))
            }
        }

        @Test("Concurrent unpin arriving while pinExternalWorkspaceSource is suspended in storage.stage waits for commit and removes only target pin (#11)")
        @MainActor
        func concurrentUnpinDuringStagedPinWaitsForPersistAndRemovesOnlyTargetPin() async throws {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-unpin-stage-race-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let notesFile = tempDir.appendingPathComponent("agent-notes.json")

            let sessionID = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: sessionID)
            let sourceKey = "local:\(UUID().uuidString)"
            let otherDevicePinID = UUID()
            let timedOutPinID = UUID()

            final class BlockingGate: @unchecked Sendable {
                private let condition = NSCondition()
                private var opened = false

                func open() {
                    condition.lock()
                    opened = true
                    condition.broadcast()
                    condition.unlock()
                }

                func wait() {
                    condition.lock()
                    while !opened {
                        condition.wait()
                    }
                    condition.unlock()
                }
            }

            let suspendNextStage = LockIsolated(false)
            let stageEntered = BlockingGate()
            let releaseStage = BlockingGate()
            defer {
                stageEntered.open()
                releaseStage.open()
            }

            let baseStorage = RoomNotesStorageClient.fileBacked(url: notesFile)
            let interceptingStorage = RoomNotesStorageClient(
                load: baseStorage.load,
                save: baseStorage.save,
                stage: { data in
                    let shouldSuspend = suspendNextStage.withValue { flag -> Bool in
                        if flag {
                            flag = false
                            return true
                        }
                        return false
                    }
                    let staged = try baseStorage.stage!(data)
                    if shouldSuspend {
                        stageEntered.open()
                        releaseStage.wait()
                    }
                    return staged
                }
            )

            try await withDependencies {
                $0.date = .constant(Date(timeIntervalSince1970: 1_760_000_000))
                $0[PreferencesService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = interceptingStorage
            } operation: {
                let store = AgentNotesStore(loadsAsynchronously: false)
                _ = try store.save("Shared note", id: nil, for: scope)
                _ = try await store.pinExternalWorkspaceSource(sourceKey, pinID: otherDevicePinID, for: scope)
                await store.flushPersistence()

                // Suspend timedOutPinID inside storage.stage, then send unpin for the same pinID
                // before the staged write completes (simulating timed-out pin receipt + concurrent rollback).
                suspendNextStage.setValue(true)
                let pinTask = Task {
                    try await store.pinExternalWorkspaceSource(sourceKey, pinID: timedOutPinID, for: scope)
                }
                await Task.detached { stageEntered.wait() }.value

                let sequenceWhilePinStaged = store.serializedMutationSequenceForTesting
                let unpinFinished = LockIsolated(false)
                let unpinTask = Task { @MainActor in
                    try await store.unpinExternalWorkspaceSource(sourceKey, pinID: timedOutPinID, for: scope)
                    unpinFinished.setValue(true)
                }
                // Deterministically wait until `unpinTask` has entered `withSerializedMutation` (or
                // prematurely returned under a broken pre-lock fast path) before releasing `stage`.
                let enqueueDeadline = ContinuousClock.now + .seconds(2)
                while
                    store.serializedMutationSequenceForTesting == sequenceWhilePinStaged
                    && !unpinFinished.value
                    && ContinuousClock.now < enqueueDeadline {
                    await Task.yield()
                }
                #expect(store.serializedMutationSequenceForTesting > sequenceWhilePinStaged)
                #expect(!unpinFinished.value)

                releaseStage.open()
                let created = try await pinTask.value
                #expect(created)
                try await unpinTask.value
                #expect(unpinFinished.value)
                await store.flushPersistence()

                // Target timedOutPinID MUST be gone, while otherDevicePinID survives!
                #expect(store.hasExternalPromotedWorkspaceSource(for: scope, matching: sourceKey))
                let reinsertedOther = try await store.pinExternalWorkspaceSource(sourceKey, pinID: otherDevicePinID, for: scope)
                #expect(!reinsertedOther)
                // Re-pinning timedOutPinID after removal must report `created == true` proving it was deleted from memory & disk.
                let reloadedBeforeCheck = AgentNotesStore(loadsAsynchronously: false)
                #expect(reloadedBeforeCheck.hasExternalPromotedWorkspaceSource(for: scope, matching: sourceKey))
                let timedOutWasAbsentOnDisk = try await reloadedBeforeCheck.pinExternalWorkspaceSource(
                    sourceKey,
                    pinID: timedOutPinID,
                    for: scope
                )
                #expect(timedOutWasAbsentOnDisk)
                let otherWasPresentOnDisk = try await reloadedBeforeCheck.pinExternalWorkspaceSource(
                    sourceKey,
                    pinID: otherDevicePinID,
                    for: scope
                )
                #expect(!otherWasPresentOnDisk)
            }
        }

        @Test("promoteRemoteSessionWithProtectedNotes rolls back pin when Primary disconnects before .create is sent, while post-send timeout keeps pin (#11)")
        @MainActor
        func remotePromotionRollsBackPinWhenPrimaryDisconnectsBeforeCreateSent() async throws {
            let hostA = UUID()
            let hostB = UUID()
            let sessionID = UUID()
            let paneID = UUID()
            let createCount = LockIsolated(0)
            let unpinnedReceipts = LockIsolated<[AppCoordinator.RemotePromotionPinReceipt]>([])
            let postSendOffline = LockIsolated(false)

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .inMemory()
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.workspaceRoomStore.configureTransports(
                    localHost: nil,
                    remoteHostProvider: { pairID in
                        guard pairID == "pair-a" else { return nil }
                        return WorkspaceRoomHostTransport { request in
                            if case .create = request.operation {
                                createCount.withValue { $0 += 1 }
                                if postSendOffline.value {
                                    throw WorkspaceRoomError(code: .offline, message: "Timed out after sending create")
                                }
                            }
                            return WorkspaceRoomsResponse(
                                hostID: hostA,
                                snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: [])
                            )
                        }
                    }
                )
                coordinator.workspaceRoomStore.configureSource(
                    .primaryRemoteHost(pairID: "pair-a", hostID: hostA, hostName: "Host A")
                )
                _ = await coordinator.workspaceRoomStore.refresh(forceFresh: true)

                // 1. Primary A disconnects while Host B returns a successful pin receipt ->
                // mutate rejects BEFORE sending `.create` (0 RPCs) and rolls back B's pin!
                let expectedPinID = UUID()
                await #expect(throws: WorkspaceRoomError.self) {
                    _ = try await coordinator.promoteRemoteSessionWithProtectedNotes(
                        pairID: "pair-b",
                        sessionID: sessionID,
                        hostID: hostB,
                        name: "Session B",
                        sessionPaneIDs: [paneID],
                        pinOverride: { pairID, roomID, sourceKey in
                            coordinator.workspaceRoomStore.handleRemoteHostDisconnected(pairID: "pair-a")
                            return .init(
                                pairID: pairID,
                                roomID: roomID,
                                sourceKey: sourceKey,
                                pinID: expectedPinID,
                                didCreatePin: true
                            )
                        },
                        unpinOverride: { receipt in
                            unpinnedReceipts.withValue { $0.append(receipt) }
                        }
                    )
                }
                #expect(createCount.value == 0)
                #expect(unpinnedReceipts.value.count == 1)
                #expect(unpinnedReceipts.value.first?.pinID == expectedPinID)

                // 2. When Host B is also offline for immediate unpin, real rollback queues PendingRemoteNoteUnpin!
                let queuedPinID = UUID()
                await #expect(throws: WorkspaceRoomError.self) {
                    _ = try await coordinator.promoteRemoteSessionWithProtectedNotes(
                        pairID: "pair-b",
                        sessionID: sessionID,
                        hostID: hostB,
                        name: "Session B",
                        sessionPaneIDs: [paneID],
                        pinOverride: { pairID, roomID, sourceKey in
                            .init(
                                pairID: pairID,
                                roomID: roomID,
                                sourceKey: sourceKey,
                                pinID: queuedPinID,
                                didCreatePin: true
                            )
                        }
                    )
                }
                #expect(createCount.value == 0)
                #expect(
                    coordinator.workspaceRoomStore.pendingRemoteNoteUnpins(forPairID: "pair-b")
                        .contains(where: { $0.roomID == sessionID && $0.pinID == queuedPinID })
                )

                // 3. Preserved path: Primary A reconnects, `.create` IS sent and times out with `.offline` -> MUST NOT roll back!
                _ = await coordinator.workspaceRoomStore.refresh(forceFresh: true)
                postSendOffline.setValue(true)
                unpinnedReceipts.setValue([])
                await #expect(throws: WorkspaceRoomError.self) {
                    _ = try await coordinator.promoteRemoteSessionWithProtectedNotes(
                        pairID: "pair-b",
                        sessionID: sessionID,
                        hostID: hostB,
                        name: "Session B",
                        sessionPaneIDs: [paneID],
                        pinOverride: { pairID, roomID, sourceKey in
                            .init(
                                pairID: pairID,
                                roomID: roomID,
                                sourceKey: sourceKey,
                                pinID: UUID(),
                                didCreatePin: true
                            )
                        },
                        unpinOverride: { receipt in
                            unpinnedReceipts.withValue { $0.append(receipt) }
                        }
                    )
                }
                #expect(createCount.value == 1)
                #expect(unpinnedReceipts.value.isEmpty)
            }
        }

        @Test("Pre-pin in-flight stale refresh R1 returning old S after R0 cannot mark a new promotion pin landed or lose Notes on R2 delete (#1/#11)")
        @MainActor
        func prePinInFlightStaleRefreshCannotRetireNewPromotionPin() async throws {
            let hostA = UUID()
            let hostB = UUID()
            let sessionID = UUID()
            let sourceKeyA = "local:\(hostA.uuidString)"
            let tOld = Date(timeIntervalSince1970: 1_760_000_000)
            let tNew = Date(timeIntervalSince1970: 1_760_000_500)
            let liveIdentity = WorkspacePaneIdentity(serverID: "b:1", sessionID: sessionID, windowID: UUID(), paneID: UUID())
            let liveLine = makeTmuxListPanesLine(
                paneID: "%1",
                sessionName: "r0-repromote",
                windowID: "@1",
                command: "zsh",
                currentPath: "/tmp/r0-repromote",
                directoryPath: "/tmp/r0-repromote",
                identity: liveIdentity
            )
            let hasLivePanes = LockIsolated(true)
            let phaseA = LockIsolated(0)
            let r1Entered = AsyncStream<Void>.makeStream()
            let releaseR1 = AsyncStream<Void>.makeStream()
            defer {
                r1Entered.continuation.finish()
                releaseR1.continuation.finish()
            }

            try await withDependencies {
                $0.date = .constant(tOld)
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[RoomNotesStorageClient.self] = .inMemory()
                $0[LayoutStore.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[DockIconService.self].refreshActivationPolicy = { }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args.contains("list-panes") {
                        if hasLivePanes.value {
                            return ProcessResult(exitCode: 0, stdout: Data((liveLine + "\n").utf8), stderr: Data())
                        }
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no server running\n".utf8))
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let hostBCoord = AppCoordinator()
                await hostBCoord.agentNotes.ensureLoaded()
                let recovery = WorkspaceRecoveryController(
                    store: .inMemory(),
                    tmux: WorkspaceTmuxClient(
                        capture: { .init(serverID: "b:1", sessions: []) },
                        restore: { _ in .init(state: .init(serverID: "b:1", sessions: []), failures: [], createdPaneIDs: []) }
                    ),
                    system: .init(bootID: { "boot-b" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                    mode: { .layoutAndAgents },
                    captureExtras: { $0 },
                    present: { _, _ in },
                    resumeAgents: { source, _, _, _ in (source, []) },
                    resolveHostID: { _ in hostB }
                )
                await recovery.start(periodic: false)
                hostBCoord.workspaceRecovery = recovery
                hostBCoord.workspaceRecoveryReady = true
                hostBCoord.workspaceRoomStore.onNotesReconcileStateChanged = { [weak hostBCoord] in
                    hostBCoord?.refreshResourceRooms()
                }
                hostBCoord.workspaceRoomStore.configureTransports(
                    localHost: nil,
                    remoteHostProvider: { pairID in
                        guard pairID == "pair-a" else { return nil }
                        return WorkspaceRoomHostTransport { _ in
                            switch phaseA.value {
                            case 0:
                                // R0: B does NOT have S yet (`supersededCreatedAt` will be nil!).
                                return WorkspaceRoomsResponse(
                                    hostID: hostA,
                                    snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: [])
                                )
                            case 1:
                                // R1: Started BEFORE pin, suspended in flight, returning OLD S!
                                r1Entered.continuation.yield()
                                for await _ in releaseR1.stream {
                                    break
                                }
                                return WorkspaceRoomsResponse(
                                    hostID: hostA,
                                    snapshot: WorkspaceRoomsSnapshot(
                                        revision: 2,
                                        rooms: [WorkspaceRoom(id: sessionID, name: "S", notesHostID: hostB, revision: 2, createdAt: tOld, members: [])]
                                    )
                                )
                            case 2:
                                // R2: Delete snapshot arriving before A's new Room S commits.
                                return WorkspaceRoomsResponse(
                                    hostID: hostA,
                                    snapshot: WorkspaceRoomsSnapshot(revision: 3, rooms: [])
                                )
                            case 3:
                                // R3: Post-pin snapshot confirming new Room S landed.
                                return WorkspaceRoomsResponse(
                                    hostID: hostA,
                                    snapshot: WorkspaceRoomsSnapshot(
                                        revision: 4,
                                        rooms: [WorkspaceRoom(id: sessionID, name: "S", notesHostID: hostB, revision: 1, createdAt: tNew, members: [])]
                                    )
                                )
                            default:
                                // R4: Genuine deletion after landing.
                                return WorkspaceRoomsResponse(
                                    hostID: hostA,
                                    snapshot: WorkspaceRoomsSnapshot(revision: 5, rooms: [])
                                )
                            }
                        }
                    }
                )
                hostBCoord.workspaceRoomStore.configureSource(.primaryRemoteHost(pairID: "pair-a", hostID: hostA, hostName: "Host A"))
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                #expect(hostBCoord.workspaceRoomStore.room(id: sessionID) == nil)
                let panes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(panes)

                let scope = RoomNoteScope(hostID: nil, roomID: sessionID)
                _ = try hostBCoord.agentNotes.save("R0 in-flight note", id: nil, for: scope)
                await hostBCoord.agentNotes.flushPersistence()

                // 1. Start stale query R1 while B is on R0 and suspend it in flight.
                phaseA.setValue(1)
                let staleRefreshTask = Task { @MainActor in
                    await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                }
                for await _ in r1Entered.stream {
                    break
                }

                // 2. While B still holds R0 (`supersededCreatedAt == nil`), A deletes old S and sends a new pin.
                let keyA = AppCoordinator.SameSourcePromotionKey(sourceKey: sourceKeyA, roomID: sessionID)
                _ = try await hostBCoord.handleRoomNotes(
                    ManageRoomNotes(
                        roomID: sessionID,
                        operation: .pinPromotionSource(sourceKey: sourceKeyA, pinID: UUID()),
                        workspaceSourceKey: sourceKeyA
                    ),
                    senderID: "pair-a"
                )
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[keyA]?.supersededCreatedAt == nil)
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[keyA]?.landed == false)

                // 3. Release pre-pin R1 (containing old S) -> MUST NOT mark the new pin landed!
                releaseR1.continuation.finish()
                _ = await staleRefreshTask.value
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.workspaceRoomStore.room(id: sessionID) != nil)
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[keyA]?.landed == false)

                // 4. R2 delete arrives and last pane exits before R3 -> Notes & pin MUST survive!
                phaseA.setValue(2)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                hasLivePanes.setValue(false)
                let emptyPanes = await hostBCoord.tmuxService.refreshPanes()
                hostBCoord.updateResourceRooms(emptyPanes)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["R0 in-flight note"])
                #expect(hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: sourceKeyA))

                // 5. Post-pin R3 confirms new Room S -> landed becomes true and Notes survive.
                phaseA.setValue(3)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.sameSourcePromotedNoteObservedAt[keyA]?.landed == true)
                #expect(hostBCoord.agentNotes.notes(for: scope).map(\.text) == ["R0 in-flight note"])

                // 6. Preserved path: post-landing genuine delete R4 prunes Notes and pin cleanly.
                phaseA.setValue(4)
                _ = await hostBCoord.workspaceRoomStore.refresh(forceFresh: true)
                await hostBCoord.agentNotes.flushPersistence()
                #expect(hostBCoord.agentNotes.notes(for: scope).isEmpty)
                #expect(!hostBCoord.agentNotes.hasExternalPromotedWorkspaceSource(for: scope, matching: sourceKeyA))
            }
        }
    }
#endif

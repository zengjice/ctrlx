#if os(macOS)
    @testable import CtrlxCore
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Darwin
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime

    @Suite("SwiftBuildQueue")
    struct SwiftBuildQueueTests {
        private static func makeTempDir(prefix: String) throws -> URL {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        private static func makePeer(
            chain: [(pid: Int32, ppid: Int32, startSec: UInt64, startUsec: UInt64)],
            sessionID: Int32? = nil,
            controllingTTY: UInt32? = nil
        ) throws -> PluginIngressPeer {
            let uid = getuid()
            let table: [Int32: PluginIngressPeer.Process] = Dictionary(uniqueKeysWithValues: chain.map { entry in
                (
                    entry.pid,
                    PluginIngressPeer.Process(
                        processID: entry.pid,
                        parentProcessID: entry.ppid,
                        userID: uid,
                        startSeconds: entry.startSec,
                        startMicroseconds: entry.startUsec,
                        sessionID: sessionID,
                        controllingTTY: controllingTTY
                    )
                )
            })
            let leafPID = try #require(chain.first?.pid)
            return try #require(PluginIngressPeer.capture(peerPID: leafPID, userID: uid) { pid in
                table[pid]
            })
        }

        private static func readSocketLineSync(_ fd: Int32) -> Data? {
            var line = Data()
            var byte: UInt8 = 0
            while true {
                let n = Darwin.read(fd, &byte, 1)
                if n == 1 {
                    if byte == UInt8(ascii: "\n") {
                        return line
                    }
                    line.append(byte)
                } else if n < 0, errno == EINTR {
                    continue
                } else {
                    return line.isEmpty ? nil : line
                }
            }
        }

        private static func makeAuthorizer(
            agents: [ManagedAgentProcessSnapshot.AgentProcess] = [],
            agentPaneShellPIDs: Set<Int32> = [],
            operatorEnabled: Bool = true
        ) -> CLICallerAuthorizer {
            CLICallerAuthorizer(
                isOperatorCLIEnabled: { operatorEnabled },
                managedAgents: {
                    ManagedAgentProcessSnapshot(
                        agents: agents,
                        agentPaneShellPIDs: agentPaneShellPIDs
                    )
                }
            )
        }

        // MARK: - AC-2: Workspace Resolution, Concurrency Cap, FIFO, Dynamic Reconfig & Grant-Time Jobs

        @Test("AC-2: Workspace resolution distinguishes Git worktrees (.git file) and unifies subdirectories")
        func workspaceResolutionSupportsGitWorktrees() throws {
            let root = try Self.makeTempDir(prefix: "bq-wt")
            defer { try? FileManager.default.removeItem(at: root) }

            let mainRepo = root.appendingPathComponent("main-repo", isDirectory: true)
            let mainSub = mainRepo.appendingPathComponent("Sources/App", isDirectory: true)
            try FileManager.default.createDirectory(at: mainRepo.appendingPathComponent(".git"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: mainSub, withIntermediateDirectories: true)

            let linkedWT = root.appendingPathComponent("wt-feature", isDirectory: true)
            let linkedSub = linkedWT.appendingPathComponent("Tests", isDirectory: true)
            try FileManager.default.createDirectory(at: linkedSub, withIntermediateDirectories: true)
            try "gitdir: ../main-repo/.git/worktrees/wt-feature\n".write(
                to: linkedWT.appendingPathComponent(".git"),
                atomically: true,
                encoding: .utf8
            )

            let rMain = try SwiftBuildCommandPlanner.resolveWorkspace(workingDirectory: mainSub.path)
            let rLinked = try SwiftBuildCommandPlanner.resolveWorkspace(workingDirectory: linkedSub.path)
            let rLinkedRoot = try SwiftBuildCommandPlanner.resolveWorkspace(workingDirectory: linkedWT.path)

            #expect(rMain.workspaceKey == mainRepo.resolvingSymlinksInPath().standardizedFileURL.path)
            #expect(rLinked.workspaceKey == linkedWT.resolvingSymlinksInPath().standardizedFileURL.path)
            #expect(rLinked.workspaceKey == rLinkedRoot.workspaceKey)
            #expect(rMain.workspaceKey != rLinked.workspaceKey)

            let override = try SwiftBuildCommandPlanner.resolveWorkspace(workingDirectory: mainSub.path, override: "custom-ws")
            #expect(override.workspaceKey == "custom-ws")

            #expect(throws: SwiftBuildQueueError.self) {
                _ = try SwiftBuildCommandPlanner.resolveWorkspace(workingDirectory: "relative/path")
            }
        }

        @Test("AC-2: Same-workspace strict FIFO, cross-workspace work-conserving, dynamic reconfig, and grant-time compiler_jobs")
        func schedulingFIFOConcurrencyAndGrantTimeCompilerJobs() async throws {
            let wsA = try Self.makeTempDir(prefix: "bq-wsA")
            let wsB = try Self.makeTempDir(prefix: "bq-wsB")
            defer {
                try? FileManager.default.removeItem(at: wsA)
                try? FileManager.default.removeItem(at: wsB)
            }

            let service = SwiftBuildQueueService(
                maxConcurrentJobs: 2,
                configuredCompilerJobs: 0,
                hostProcessorCount: 8
            )

            // A1 immediately runs with auto = 8 / 2 = 4.
            guard case let .leased(a1) = try await service.acquire(workingDirectory: wsA.path, tool: "swift", label: "A1") else {
                Issue.record("Expected leased A1")
                return
            }
            #expect(a1.job.state == .running)
            #expect(a1.job.effectiveCompilerJobs == 4)
            #expect(a1.job.compilerJobsSource == .auto)

            // A2 shares wsA -> must queue even though a global slot is free!
            guard case let .leased(a2) = try await service.acquire(workingDirectory: wsA.path, tool: "swift", label: "A2") else {
                Issue.record("Expected leased A2")
                return
            }
            #expect(a2.job.state == .queued)
            #expect(a2.queuePosition == 1)
            #expect(a2.job.effectiveCompilerJobs == nil)

            // B1 is another workspace -> work-conserving: uses the free 2nd slot immediately!
            guard case let .leased(b1) = try await service.acquire(workingDirectory: wsB.path, tool: "xcodebuild", label: "B1") else {
                Issue.record("Expected leased B1")
                return
            }
            #expect(b1.job.state == .running)
            #expect(b1.job.effectiveCompilerJobs == 4)

            // Lower max_parallel to 1 -> already-running A1 & B1 are preserved!
            let lowered = await service.updateConfiguration(maxConcurrentJobs: 1, configuredCompilerJobs: 3)
            #expect(lowered.maxConcurrentJobs == 1)
            #expect(lowered.configuredCompilerJobs == 3)
            let snapAfterLower = await service.snapshot()
            #expect(snapAfterLower.runningJobs.count == 2)
            #expect(snapAfterLower.queuedJobs.map(\.id) == [a2.job.id])

            // Release A1 -> still 1 running (B1) == maxConcurrentJobs (1), so A2 stays queued.
            _ = await service.release(jobID: a1.job.id, exitCode: 0)
            let snapStillQueued = await service.snapshot()
            #expect(snapStillQueued.runningJobs.map(\.id) == [b1.job.id])
            #expect(snapStillQueued.queuedJobs.map(\.id) == [a2.job.id])

            // Raise max_parallel back to 2 -> A2 wakes immediately AND uses the updated fixed compiler_jobs = 3!
            _ = await service.updateConfiguration(maxConcurrentJobs: 2)
            var grantedA2: SwiftBuildJobRecord?
            for await event in a2.stream {
                if case let .granted(record) = event {
                    grantedA2 = record
                    break
                }
            }
            let a2Record = try #require(grantedA2)
            #expect(a2Record.state == .running)
            #expect(a2Record.effectiveCompilerJobs == 3)
            #expect(a2Record.compilerJobsSource == .configured)

            _ = await service.release(jobID: b1.job.id, exitCode: 0)
            _ = await service.release(jobID: a2.job.id, exitCode: 0)
            let finalSnap = await service.snapshot()
            #expect(finalSnap.runningJobs.isEmpty)
            #expect(finalSnap.queuedJobs.isEmpty)
            #expect(finalSnap.recentCompletedJobs.count == 3)
        }

        // MARK: - P1-1: Lease Holder vs Cancel Ownership vs Nested Re-entrancy

        @Test("P1-1: Only exact lease holder may call build.release; sibling/Agent/Operator must use build.cancel")
        func releaseRestrictedToExactHolderWhileCancelFollowsOwnership() async throws {
            let ws = try Self.makeTempDir(prefix: "bq-p11")
            defer { try? FileManager.default.removeItem(at: ws) }

            let service = SwiftBuildQueueService(maxConcurrentJobs: 1, hostProcessorCount: 4)
            let agentARoot = try Self.makePeer(chain: [(1100, 1, 10, 1)])
            let agentBRoot = try Self.makePeer(chain: [(1200, 1, 10, 2)])
            let authorizer = Self.makeAuthorizer(
                agents: [
                    .init(processID: 1100, runtimeID: agentARoot.processes[0].runtimeID),
                    .init(processID: 1200, runtimeID: agentBRoot.processes[0].runtimeID),
                ]
            )

            // CLI 1 (PID 1105) launched under Agent A (PID 1100) acquires lease on ws.
            let cli1Peer = try Self.makePeer(chain: [(1105, 1100, 20, 1), (1100, 1, 10, 1)])
            let cli1Holder = SwiftBuildLeaseHolder(processID: 1105, runtimeID: cli1Peer.processes[0].runtimeID)
            let siblingUnderSameAgent = try Self.makePeer(chain: [(1106, 1100, 21, 1), (1100, 1, 10, 1)])
            let agentBPeer = try Self.makePeer(chain: [(1205, 1200, 22, 1), (1200, 1, 10, 2)])
            let operatorPeer = try Self.makePeer(chain: [(9001, 1, 50, 1)])

            guard case let .leased(lease1) = try await service.acquire(
                workingDirectory: ws.path,
                tool: "swift",
                label: "swift build",
                owner: .agent(processID: 1100, runtimeID: agentARoot.processes[0].runtimeID),
                holder: cli1Holder,
                peer: cli1Peer
            ) else {
                Issue.record("Expected leased lease1")
                return
            }

            // Sibling CLI (PID 1106) under same Agent A MUST NOT be treated as nested -> queues behind lease1!
            guard case let .leased(lease2) = try await service.acquire(
                workingDirectory: ws.path,
                tool: "swift",
                label: "swift test",
                owner: .agent(processID: 1100, runtimeID: agentARoot.processes[0].runtimeID),
                holder: SwiftBuildLeaseHolder(processID: 1106, runtimeID: siblingUnderSameAgent.processes[0].runtimeID),
                peer: siblingUnderSameAgent
            ) else {
                Issue.record("Sibling CLI under same Agent must queue, not nested-passthrough")
                return
            }
            #expect(lease2.job.state == .queued)

            // Genuine child descendant (PID 1109 -> 1108 -> 1105 -> 1100) MUST trigger nested pass-through!
            let nestedDescendant = try Self.makePeer(chain: [
                (1109, 1108, 30, 2),
                (1108, 1105, 30, 1),
                (1105, 1100, 20, 1),
                (1100, 1, 10, 1),
            ])
            let nestedResult = try await service.acquire(
                workingDirectory: ws.path,
                tool: "swift",
                label: "swift build",
                owner: .agent(processID: 1100, runtimeID: agentARoot.processes[0].runtimeID),
                holder: SwiftBuildLeaseHolder(processID: 1109, runtimeID: nestedDescendant.processes[0].runtimeID),
                peer: nestedDescendant
            )
            guard case let .nestedPassthrough(parentID, inheritedJobs, _) = nestedResult else {
                Issue.record("Expected nestedPassthrough for genuine child descendant of lease holder")
                return
            }
            #expect(parentID == lease1.job.id)
            #expect(inheritedJobs == lease1.job.effectiveCompilerJobs)

            // Sibling, owning Agent root, Agent B, AND Operator MUST all be rejected from `build.release`!
            for (name, caller) in [
                ("sibling", siblingUnderSameAgent),
                ("agentA", agentARoot),
                ("agentB", agentBPeer),
                ("operator", operatorPeer),
            ] {
                let relResp = await SwiftBuildQueueCLIService.handle(
                    JSONRPCRequest(
                        id: "rel-\(name)",
                        method: "build.release",
                        params: ["job_id": .string(lease1.job.id.uuidString), "exit_code": .int(0), "state": .string("succeeded")]
                    ),
                    peer: caller,
                    service: service,
                    authorizer: authorizer,
                    persistConfiguration: { _ in }
                )
                #expect(!relResp.ok, "Expected \(name) to be rejected from build.release")
                #expect(relResp.error?.code == "lease_holder_only")
            }

            // Lease 1 must STILL be running and lease 2 STILL queued!
            #expect(await service.job(id: lease1.job.id)?.job.state == .running)
            #expect(await service.job(id: lease2.job.id)?.job.state == .queued)

            // Cross-Agent cancel (Agent B cancelling Agent A's lease) MUST fail with `agent_denied`.
            let crossCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "c-cross", method: "build.cancel", params: ["job_id": .string(lease1.job.id.uuidString)]),
                peer: agentBPeer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!crossCancel.ok)
            #expect(crossCancel.error?.code == "agent_denied")

            // Owning Agent (or Operator) CAN request cancel of running lease1 -> emits cancelRequested, keeps slot reserved!
            let ownCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "c-own", method: "build.cancel", params: ["job_id": .string(lease1.job.id.uuidString), "reason": .string("superseded")]),
                peer: siblingUnderSameAgent,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(ownCancel.ok)
            var sawCancelRequested = false
            for await event in lease1.stream {
                if case let .cancelRequested(jobID, reason) = event {
                    #expect(jobID == lease1.job.id)
                    #expect(reason == "superseded")
                    sawCancelRequested = true
                    break
                }
            }
            #expect(sawCancelRequested)
            // Workspace slot MUST stay reserved until cli1Peer actually calls build.release!
            #expect(await service.job(id: lease2.job.id)?.job.state == .queued)

            // Exact holder (`cli1Peer`) CAN call `build.release` -> frees slot & promotes lease2!
            let holderRelease = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(
                    id: "rel-holder",
                    method: "build.release",
                    params: ["job_id": .string(lease1.job.id.uuidString), "exit_code": .int(130), "state": .string("cancelled")]
                ),
                peer: cli1Peer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(holderRelease.ok)
            #expect(await service.job(id: lease1.job.id)?.job.state == .cancelled)
            #expect(await service.job(id: lease2.job.id)?.job.state == .running)

            // Operator-only config mutation denied to Agent, allowed to Operator.
            let agentCfg = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "cfg-a", method: "build.config.set", params: ["max_parallel": .int(2)]),
                peer: cli1Peer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!agentCfg.ok)
            #expect(agentCfg.error?.code == "operator_only")

            let opCfg = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "cfg-op", method: "build.config.set", params: ["max_parallel": .int(2)]),
                peer: operatorPeer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(opCfg.ok)
            await service.shutdown()
        }

        @Test("P2-8: Script-wrapped builds remain cancellable from the same terminal with external CLI disabled while keeping release holder-only")
        func scriptWrappedSameTerminalCancelWithOperatorDisabled() async throws {
            let ws = try Self.makeTempDir(prefix: "bq-p28")
            defer { try? FileManager.default.removeItem(at: ws) }

            let service = SwiftBuildQueueService(maxConcurrentJobs: 1, hostProcessorCount: 4)
            let agentInTerm1 = try Self.makePeer(
                chain: [(550, 500, 15, 1), (500, 1, 10, 1)],
                sessionID: 500,
                controllingTTY: 0x1000_0005
            )
            let authorizer = Self.makeAuthorizer(
                agents: [.init(processID: 550, runtimeID: agentInTerm1.processes[0].runtimeID)],
                operatorEnabled: false
            )

            // Terminal 1 (`zsh` 500, sid=500, tty=0x10000005) submits through bash -> python3 -> ctrlx.
            let scriptSubmitPeer = try Self.makePeer(
                chain: [
                    (503, 502, 23, 1), // ctrlx build run
                    (502, 501, 22, 1), // python3 local_build.py queued-build
                    (501, 500, 21, 1), // bash unit-tests.sh
                    (500, 1, 10, 1),   // Terminal 1 zsh (session leader)
                ],
                sessionID: 500,
                controllingTTY: 0x1000_0005
            )
            let sameTerminalCancelPeer = try Self.makePeer(
                chain: [
                    (510, 500, 30, 1), // ctrlx build cancel
                    (500, 1, 10, 1),   // Same Terminal 1 zsh
                ],
                sessionID: 500,
                controllingTTY: 0x1000_0005
            )
            let otherTerminalCancelPeer = try Self.makePeer(
                chain: [
                    (610, 600, 31, 1), // ctrlx build cancel in Terminal 2
                    (600, 1, 11, 1),   // Different Terminal 2 zsh
                ],
                sessionID: 600,
                controllingTTY: 0x1000_0006
            )
            let headlessPeer = try Self.makePeer(
                chain: [
                    (710, 700, 32, 1),
                    (700, 1, 12, 1),
                ],
                sessionID: 700,
                controllingTTY: nil
            )
            // P2-8 (Round 2): Detached `setsid()` child AND separate-PTY child that STILL have
            // Terminal 1's shell (PID 500) in their ancestor chain MUST NOT be allowed to cancel!
            let uid = getuid()
            let term1LeaderProcess = PluginIngressPeer.Process(
                processID: 500, parentProcessID: 1, userID: uid,
                startSeconds: 10, startMicroseconds: 1,
                sessionID: 500, controllingTTY: 0x1000_0005
            )
            let detachedFromTerm1Table: [Int32: PluginIngressPeer.Process] = [
                560: .init(processID: 560, parentProcessID: 500, userID: uid, startSeconds: 40, startMicroseconds: 1, sessionID: 560, controllingTTY: nil),
                500: term1LeaderProcess,
            ]
            let detachedFromTerm1Peer = try #require(PluginIngressPeer.capture(peerPID: 560, userID: uid) { detachedFromTerm1Table[$0] })
            #expect(detachedFromTerm1Peer.controllingTerminalLeader == nil)

            let differentTTYFromTerm1Table: [Int32: PluginIngressPeer.Process] = [
                571: .init(processID: 571, parentProcessID: 570, userID: uid, startSeconds: 42, startMicroseconds: 1, sessionID: 570, controllingTTY: 0x1000_0099),
                570: .init(processID: 570, parentProcessID: 500, userID: uid, startSeconds: 41, startMicroseconds: 1, sessionID: 570, controllingTTY: 0x1000_0099),
                500: term1LeaderProcess,
            ]
            let differentTTYFromTerm1Peer = try #require(PluginIngressPeer.capture(peerPID: 571, userID: uid) { differentTTYFromTerm1Table[$0] })
            #expect(differentTTYFromTerm1Peer.controllingTerminalLeader?.processID == 570)

            var pair: [Int32] = [-1, -1]
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            let serverFD = pair[0]
            let clientFD = pair[1]
            _ = fcntl(serverFD, F_SETFD, FD_CLOEXEC)
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            let writer = APISocketStreamWriter(fd: serverFD)
            let acquireTask = Task {
                await SwiftBuildQueueCLIService.handleStream(
                    JSONRPCRequest(id: "p28-acq", method: "build.acquire", params: ["cwd": .string(ws.path), "tool": .string("swift"), "label": .string("unit-tests")]),
                    peer: scriptSubmitPeer,
                    writer: writer,
                    service: service,
                    authorizer: authorizer
                )
                Darwin.close(serverFD)
            }
            defer { Darwin.close(clientFD) }

            let hsLine = await withCheckedContinuation { cont in
                Thread.detachNewThread { cont.resume(returning: Self.readSocketLineSync(clientFD)) }
            }
            let hs = try JSONDecoder().decode(JSONRPCResponse.self, from: #require(hsLine))
            let jobID = try #require(hs.result?["job"]?.objectValue?["id"]?.stringValue)

            // 1. Same terminal MUST NOT be allowed to call `build.release` (P1-1 preserved).
            let sameTermRelease = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "p28-rel", method: "build.release", params: ["job_id": .string(jobID), "exit_code": .int(0), "state": .string("succeeded")]),
                peer: sameTerminalCancelPeer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!sameTermRelease.ok)
            #expect(sameTermRelease.error?.code == "lease_holder_only")

            // 2. Different terminal & headless caller MUST be rejected (`operator_disabled`), and Agent in same terminal rejected (`agent_denied`).
            let otherTermCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "p28-other", method: "build.cancel", params: ["job_id": .string(jobID)]),
                peer: otherTerminalCancelPeer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!otherTermCancel.ok)
            #expect(otherTermCancel.error?.code == "operator_disabled")

            let headlessCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "p28-headless", method: "build.cancel", params: ["job_id": .string(jobID)]),
                peer: headlessPeer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!headlessCancel.ok)
            #expect(headlessCancel.error?.code == "operator_disabled")

            // Shared ancestor PID 500 MUST NOT allow a detached `setsid()` session or different PTY to cancel!
            let detachedSharedAncestorCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "p28-detached-500", method: "build.cancel", params: ["job_id": .string(jobID)]),
                peer: detachedFromTerm1Peer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!detachedSharedAncestorCancel.ok)
            #expect(detachedSharedAncestorCancel.error?.code == "operator_disabled")

            let differentTTYSharedAncestorCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "p28-difftty-500", method: "build.cancel", params: ["job_id": .string(jobID)]),
                peer: differentTTYFromTerm1Peer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!differentTTYSharedAncestorCancel.ok)
            #expect(differentTTYSharedAncestorCancel.error?.code == "operator_disabled")

            // Also verify direct (non-script) Terminal 1 submission (`parentProcessID == 500`) rejects detached `setsid()`!
            let directOwner = SwiftBuildJobOwner.localCaller(
                processID: 505,
                runtimeID: "\(uid):505:25:1",
                parentProcessID: 500,
                parentRuntimeID: term1LeaderProcess.runtimeID,
                callerSessionID: 500,
                terminalLeaderProcessID: 500,
                terminalLeaderRuntimeID: term1LeaderProcess.runtimeID,
                terminalControllingTTY: 0x1000_0005
            )
            let emptySnap = ManagedAgentProcessSnapshot(agents: [])
            #expect(directOwner.matches(peer: sameTerminalCancelPeer, snapshot: emptySnap))
            #expect(!directOwner.matches(peer: detachedFromTerm1Peer, snapshot: emptySnap))
            #expect(!directOwner.matches(peer: differentTTYFromTerm1Peer, snapshot: emptySnap))

            // P2-8 (Round 3): Detached `setsid()` descendant of the lease holder itself (PID 503 in ancestor chain!)
            // MUST NOT bypass terminal-session validation via `peer.contains`, while non-detached same-terminal
            // descendant of PID 503 (or PID 503 itself) still matches!
            let holderProcess = PluginIngressPeer.Process(
                processID: 503, parentProcessID: 502, userID: uid,
                startSeconds: 23, startMicroseconds: 1,
                sessionID: 500, controllingTTY: 0x1000_0005
            )
            let pyProcess = PluginIngressPeer.Process(
                processID: 502, parentProcessID: 501, userID: uid,
                startSeconds: 22, startMicroseconds: 1,
                sessionID: 500, controllingTTY: 0x1000_0005
            )
            let bashProcess = PluginIngressPeer.Process(
                processID: 501, parentProcessID: 500, userID: uid,
                startSeconds: 21, startMicroseconds: 1,
                sessionID: 500, controllingTTY: 0x1000_0005
            )
            let detachedHolderDescendantTable: [Int32: PluginIngressPeer.Process] = [
                590: .init(processID: 590, parentProcessID: 503, userID: uid, startSeconds: 45, startMicroseconds: 1, sessionID: 590, controllingTTY: nil),
                503: holderProcess,
                502: pyProcess,
                501: bashProcess,
                500: term1LeaderProcess,
            ]
            let detachedHolderDescendant = try #require(PluginIngressPeer.capture(peerPID: 590, userID: uid) { detachedHolderDescendantTable[$0] })
            #expect(detachedHolderDescendant.controllingTerminalLeader == nil)
            let detachedDescendantCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "p28-detached-desc", method: "build.cancel", params: ["job_id": .string(jobID)]),
                peer: detachedHolderDescendant,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!detachedDescendantCancel.ok)
            #expect(detachedDescendantCancel.error?.code == "operator_disabled")

            let sameTermHolderDescendantTable: [Int32: PluginIngressPeer.Process] = [
                592: .init(processID: 592, parentProcessID: 503, userID: uid, startSeconds: 46, startMicroseconds: 1, sessionID: 500, controllingTTY: 0x1000_0005),
                503: holderProcess,
                502: pyProcess,
                501: bashProcess,
                500: term1LeaderProcess,
            ]
            let sameTermHolderDescendant = try #require(PluginIngressPeer.capture(peerPID: 592, userID: uid) { sameTermHolderDescendantTable[$0] })
            let jobUUID = try #require(UUID(uuidString: jobID))
            let currentJobOwner = try #require(await service.job(id: jobUUID)?.job.owner)
            #expect(currentJobOwner.matches(peer: scriptSubmitPeer, snapshot: emptySnap))
            #expect(currentJobOwner.matches(peer: sameTermHolderDescendant, snapshot: emptySnap))
            #expect(!currentJobOwner.matches(peer: detachedHolderDescendant, snapshot: emptySnap))

            let agentCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "p28-agent", method: "build.cancel", params: ["job_id": .string(jobID)]),
                peer: agentInTerm1,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(!agentCancel.ok)
            #expect(agentCancel.error?.code == "agent_denied")

            // 3. Same terminal CAN cancel the script-wrapped build even with external CLI writes disabled!
            let sameTermCancel = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "p28-same", method: "build.cancel", params: ["job_id": .string(jobID), "reason": .string("terminal_cancel")]),
                peer: sameTerminalCancelPeer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(sameTermCancel.ok)
            let cancelEventLine = await withCheckedContinuation { cont in
                Thread.detachNewThread { cont.resume(returning: Self.readSocketLineSync(clientFD)) }
            }
            let cancelEvent = try JSONDecoder().decode(JSONRPCStreamEvent.self, from: #require(cancelEventLine))
            #expect(cancelEvent.event == "build.cancel_requested")

            // Exact acquiring CLI still succeeds on `build.release`.
            let exactRelease = await SwiftBuildQueueCLIService.handle(
                JSONRPCRequest(id: "p28-exact-rel", method: "build.release", params: ["job_id": .string(jobID), "exit_code": .int(130), "state": .string("cancelled")]),
                peer: scriptSubmitPeer,
                service: service,
                authorizer: authorizer,
                persistConfiguration: { _ in }
            )
            #expect(exactRelease.ok)
            await acquireTask.value
            await service.shutdown()
        }

        // MARK: - P2-1 Privacy & P2-3 Bounds-Checked Release Validation & Disconnect Auto-Release

        @Test("P2-1 / P2-3 / AC-4: Host never stores raw command args, validates exit_code bounds, and releases on socket EOF")
        func privacyReleaseValidationAndSocketEOFRelease() async throws {
            let ws = try Self.makeTempDir(prefix: "bq-eof")
            defer { try? FileManager.default.removeItem(at: ws) }

            let service = SwiftBuildQueueService(maxConcurrentJobs: 1, hostProcessorCount: 4)
            let authorizer = Self.makeAuthorizer()
            let peer1 = try Self.makePeer(chain: [(8101, 1, 100, 1)])
            let peer2 = try Self.makePeer(chain: [(8102, 1, 100, 2)])

            // 1. Nil peer rejected across all unary & streaming methods.
            for method in SwiftBuildQueueCLIService.methods {
                let resp = await SwiftBuildQueueCLIService.handle(
                    JSONRPCRequest(id: "nil-\(method)", method: method, params: [:]),
                    peer: nil,
                    service: service,
                    authorizer: authorizer,
                    persistConfiguration: { _ in }
                )
                #expect(!resp.ok)
                #expect(resp.error?.code == "caller_unverified" || resp.error?.code == "operator_only")
            }

            // 2. Real socketpair `build.acquire`: Host ignores any extra raw `command` field and only exposes `tool` + `label`.
            var pair1: [Int32] = [-1, -1]
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair1) == 0)
            let serverFD1 = pair1[0]
            let clientFD1 = pair1[1]
            _ = fcntl(serverFD1, F_SETFD, FD_CLOEXEC)
            _ = fcntl(clientFD1, F_SETFD, FD_CLOEXEC)
            let writer1 = APISocketStreamWriter(fd: serverFD1)
            let task1 = Task {
                await SwiftBuildQueueCLIService.handleStream(
                    JSONRPCRequest(
                        id: "acq-1",
                        method: "build.acquire",
                        params: [
                            "cwd": .string(ws.path),
                            "tool": .string("/usr/bin/swift"),
                            "label": .string("swift build"),
                            "command": .array([.string("swift"), .string("build"), .string("-DTOKEN=topsecret")]),
                        ]
                    ),
                    peer: peer1,
                    writer: writer1,
                    service: service,
                    authorizer: authorizer
                )
                Darwin.close(serverFD1)
            }

            let hs1Line = await withCheckedContinuation { cont in
                Thread.detachNewThread { cont.resume(returning: Self.readSocketLineSync(clientFD1)) }
            }
            let hs1 = try JSONDecoder().decode(JSONRPCResponse.self, from: #require(hs1Line))
            #expect(hs1.ok)
            let job1Obj = try #require(hs1.result?["job"]?.objectValue)
            let job1ID = try #require(job1Obj["id"]?.stringValue)
            #expect(job1Obj["state"]?.stringValue == "running")
            #expect(job1Obj["tool"]?.stringValue == "swift")
            #expect(job1Obj["label"]?.stringValue == "swift build")
            #expect(job1Obj["command"] == nil)
            let serializedHS1 = String(bytes: try JSONEncoder().encode(hs1), encoding: .utf8) ?? ""
            #expect(!serializedHS1.contains("topsecret"))

            // 3. P2-3: Invalid exit_code values (Int.max, -1, 256, non-int) and invalid state return `invalid_params` without crashing.
            for badParams in [
                ["job_id": JSONValue.string(job1ID), "exit_code": .int(Int.max)],
                ["job_id": .string(job1ID), "exit_code": .int(-1)],
                ["job_id": .string(job1ID), "exit_code": .int(256)],
                ["job_id": .string(job1ID), "exit_code": .string("0")],
                ["job_id": .string(job1ID), "state": .string("running")],
                ["job_id": .string(job1ID), "state": .string("unknown")],
            ] {
                let badResp = await SwiftBuildQueueCLIService.handle(
                    JSONRPCRequest(id: "bad-rel", method: "build.release", params: badParams),
                    peer: peer1,
                    service: service,
                    authorizer: authorizer,
                    persistConfiguration: { _ in }
                )
                #expect(!badResp.ok)
                #expect(badResp.error?.code == "invalid_params")
            }

            // 4. Second client queues behind peer1; closing peer1's socket (simulated crash/EOF) immediately releases slot & promotes peer2!
            var pair2: [Int32] = [-1, -1]
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair2) == 0)
            let serverFD2 = pair2[0]
            let clientFD2 = pair2[1]
            _ = fcntl(serverFD2, F_SETFD, FD_CLOEXEC)
            _ = fcntl(clientFD2, F_SETFD, FD_CLOEXEC)
            let writer2 = APISocketStreamWriter(fd: serverFD2)
            let task2 = Task {
                await SwiftBuildQueueCLIService.handleStream(
                    JSONRPCRequest(id: "acq-2", method: "build.acquire", params: ["cwd": .string(ws.path), "tool": .string("swift"), "label": .string("swift test")]),
                    peer: peer2,
                    writer: writer2,
                    service: service,
                    authorizer: authorizer
                )
                Darwin.close(serverFD2)
            }

            let hs2Line = await withCheckedContinuation { cont in
                Thread.detachNewThread { cont.resume(returning: Self.readSocketLineSync(clientFD2)) }
            }
            let hs2 = try JSONDecoder().decode(JSONRPCResponse.self, from: #require(hs2Line))
            #expect(hs2.result?["job"]?.objectValue?["state"]?.stringValue == "queued")

            // Crash/disconnect peer1!
            Darwin.close(clientFD1)
            await task1.value

            let grantedLine = await withCheckedContinuation { cont in
                Thread.detachNewThread { cont.resume(returning: Self.readSocketLineSync(clientFD2)) }
            }
            let grantedEvent = try JSONDecoder().decode(JSONRPCStreamEvent.self, from: #require(grantedLine))
            #expect(grantedEvent.event == "build.granted")
            #expect(grantedEvent.data?["job"]?.objectValue?["state"]?.stringValue == "running")

            // Clean up peer2
            Darwin.close(clientFD2)
            await task2.value
            await service.shutdown()
        }

        // MARK: - AC-4: Installer Quit Guard & Normal Shutdown Semantics

        @Test("AC-4: Installer quit rejects busy queue, locks admission atomically when idle, and normal shutdown preserves running local builds")
        func installerQuitGuardAndShutdownSemantics() async throws {
            let ws = try Self.makeTempDir(prefix: "bq-quit")
            defer { try? FileManager.default.removeItem(at: ws) }

            let service = SwiftBuildQueueService(maxConcurrentJobs: 1, hostProcessorCount: 4)
            guard case let .leased(running) = try await service.acquire(workingDirectory: ws.path, tool: "swift", label: "running") else {
                Issue.record("Expected leased running")
                return
            }
            guard case let .leased(queued) = try await service.acquire(workingDirectory: ws.path, tool: "swift", label: "queued") else {
                Issue.record("Expected leased queued")
                return
            }

            // Busy -> installer quit rejected!
            let busyReason = service.tryBeginInstallerQuitShutdown()
            #expect(busyReason != nil)
            #expect(busyReason?.contains("2 active") == true)

            // Normal shutdown cancels queued (`host_shutdown`) and finishes running stream WITHOUT `cancelRequested`.
            await service.shutdown()
            var queuedEvents: [SwiftBuildLeaseEvent] = []
            for await ev in queued.stream {
                queuedEvents.append(ev)
            }
            #expect(queuedEvents.contains { event in
                if case let .cancelled(rec) = event {
                    return rec.cancellationReason == "host_shutdown"
                }
                return false
            })

            var runningSawCancelRequest = false
            for await ev in running.stream {
                if case .cancelRequested = ev {
                    runningSawCancelRequest = true
                }
            }
            #expect(!runningSawCancelRequest)

            // Fresh idle service -> atomic installer quit closes admission immediately.
            let idleService = SwiftBuildQueueService(maxConcurrentJobs: 1, hostProcessorCount: 4)
            #expect(idleService.tryBeginInstallerQuitShutdown() == nil)
            do {
                _ = try await idleService.acquire(workingDirectory: ws.path, tool: "swift", label: "late")
                Issue.record("Expected hostShuttingDown after installer quit locked admission")
            } catch let error as SwiftBuildQueueError {
                #expect(error == .hostShuttingDown)
            }
        }
    }
#endif

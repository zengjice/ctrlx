#if os(macOS)
    @testable import CtrlxCore
    import CtrlxEncryption
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Darwin
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerWorkflows

    @MainActor
    struct AgentScheduleCLIServiceTests {
        private static func makeInstance(
            hostID: UUID,
            paneUUID: UUID = UUID(),
            pid: Int32,
            runtimeID: String,
            conversationID: String,
            directory: String = "/work/app"
        ) -> AgentWorkflowInstance {
            AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: pid,
                processRuntimeID: runtimeID,
                workspacePane: WorkspacePaneIdentity(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: paneUUID),
                paneID: "%\(pid)",
                conversationID: conversationID,
                displayName: "Agent-\(pid)",
                workingDirectory: directory,
                capabilities: AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
        }

        private static func makePeer(pid: Int32) -> (peer: PluginIngressPeer, runtimeID: String) {
            let proc = PluginIngressPeer.Process(
                processID: pid,
                parentProcessID: 1,
                userID: 501,
                startSeconds: 1000,
                startMicroseconds: 0
            )
            let peer = PluginIngressPeer.capture(peerPID: pid, userID: 501) { queryPID in
                queryPID == pid ? proc : nil
            }!
            return (peer, proc.runtimeID)
        }

        private static func makeService(hostID: UUID, instances: [AgentWorkflowInstance], orbieDir: String? = nil) -> (AgentScheduleStore, AgentScheduleService) {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-cli-sched-\(UUID().uuidString)")
            let store = AgentScheduleStore(fileURL: dir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let service = AgentScheduleService(
                store: store,
                now: { now },
                timeZone: { TimeZone(identifier: "Asia/Shanghai")! },
                refreshInstances: { instances },
                inspectInstance: { inst in instances.first(where: { $0.agentID == inst.agentID }) ?? inst },
                checkMessageAvailability: { _, _ in nil },
                sendTrackedMessage: { _, _, _ in },
                lookupMessage: { _ in nil },
                lookupWorkflowArchive: {
                    let roleID = UUID()
                    let nodeID = UUID()
                    var def = AgentWorkflowDefinition(
                        id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
                        revision: 1,
                        name: "AutoWF",
                        hostID: hostID,
                        nodes: [AgentWorkflowNode(id: nodeID, name: "Step", agentInstanceID: roleID)],
                        edges: [],
                        entryNodeID: nodeID,
                        participants: [AgentWorkflowParticipant(agentInstanceID: roleID, name: "Worker")],
                        workingDirectory: "/work/app"
                    )
                    def.agentLaunchSpecs = [roleID: AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .existingRoom, workingDirectory: "/work/app", roomName: "Room R1")]
                    return AgentWorkflowArchive(hostID: hostID, definitions: [def], instances: instances, runs: [])
                },
                startWorkflow: { _ in throw AgentScheduleError("not invoked in auth test") },
                orbieDirectoryPath: { orbieDir }
            )
            return (store, service)
        }

        // MARK: - TC27: Every schedule.* and orbie.schedules.* method requires kernel peer capture

        @Test
        func tc27AllScheduleAndOrbieScheduleMethodsRequireKernelPeerCapture() {
            for method in AgentScheduleCLIService.methods {
                #expect(CLICallerAuthorizer.requiresPeer(for: method) == true, "Missing requiresPeer for \(method)")
            }
            let orbieScheduleMethods = [
                "orbie.schedules.list", "orbie.schedules.show", "orbie.schedules.history",
                "orbie.schedules.create", "orbie.schedules.update", "orbie.schedules.enable",
                "orbie.schedules.disable", "orbie.schedules.delete", "orbie.schedules.run_now",
            ]
            for method in orbieScheduleMethods {
                #expect(OrbieQueryService.methods.contains(method), "Missing OrbieQueryService method \(method)")
                #expect(CLICallerAuthorizer.requiresPeer(for: method) == true, "Missing requiresPeer for \(method)")
            }
        }

        // MARK: - TC28 & TC29: Tier 1 Agent self-only CRUD, 20 quota, anti-spoofing & anti-escalation

        @Test
        func tc28AndTc29SelfAgentQuotaAndPermissionBoundaries() async throws {
            let hostID = UUID()
            let (peerA1, rt101) = Self.makePeer(pid: 101)
            let (peerA2, rt102) = Self.makePeer(pid: 102)
            let (peerOperator, _) = Self.makePeer(pid: 999)
            let a1 = Self.makeInstance(hostID: hostID, pid: 101, runtimeID: rt101, conversationID: "conv-a1")
            let a2 = Self.makeInstance(hostID: hostID, pid: 102, runtimeID: rt102, conversationID: "conv-a2")
            let (_, service) = Self.makeService(hostID: hostID, instances: [a1, a2])

            let snapshot = ManagedAgentProcessSnapshot(
                agents: [
                    .init(processID: 101, runtimeID: rt101),
                    .init(processID: 102, runtimeID: rt102),
                ]
            )
            let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { snapshot })
            let now = Date(timeIntervalSince1970: 1_800_000_000)

            func call(_ method: String, params: [String: JSONValue], peer: PluginIngressPeer?, caller: AgentWorkflowInstance? = nil) async -> JSONRPCResponse {
                await AgentScheduleCLIService.handle(
                    JSONRPCRequest(id: "1", method: method, params: params),
                    peer: peer,
                    authorizer: authorizer,
                    isRemoteHost: false,
                    resolveHostID: { hostID },
                    resolveSelfAgentCaller: { p in
                        if let caller { return caller }
                        if p.contains(processID: 101, runtimeID: rt101) { return a1 }
                        if p.contains(processID: 102, runtimeID: rt102) { return a2 }
                        throw CLICallerAuthorizationError(code: "agent_denied", message: "unknown")
                    },
                    now: { now },
                    timeZone: { TimeZone(identifier: "Asia/Shanghai")! },
                    perform: { cmd, scope in try await service.handle(cmd, ownerScope: scope) }
                )
            }

            // TC28: A1 creates 20 self-managed schedules (including disabled); 21st rejected!
            var createdIDs: [(String, Int)] = []
            for i in 1...20 {
                let resp = await call("schedule.create", params: [
                    "name": .string("Self-\(i)"),
                    "action_type": .string("message"),
                    "text": .string("ping \(i)"),
                    "every": .string("5m"),
                    "enabled": .bool(i <= 15), // 15 enabled + 5 disabled = 20
                ], peer: peerA1)
                #expect(resp.error == nil, "Expected self schedule \(i) to succeed: \(String(describing: resp.error))")
                let sched = try #require(resp.result?["schedule"]?.objectValue)
                createdIDs.append((sched["id"]!.stringValue!, sched["revision"]!.intValue!))
            }

            // 21st rejected with quota_exceeded!
            let over = await call("schedule.create", params: [
                "name": .string("Self-21"),
                "action_type": .string("message"),
                "text": .string("over"),
                "every": .string("5m"),
            ], peer: peerA1)
            #expect(over.error?.code == "quota_exceeded")

            // Repeat < 1m rejected!
            let tooFast = await call("schedule.create", params: [
                "name": .string("Fast"),
                "action_type": .string("message"),
                "text": .string("fast"),
                "every": .string("30s"),
            ], peer: peerA1)
            #expect(tooFast.error != nil)

            // Deleting 1 allows creating again!
            let delResp = await call("schedule.delete", params: ["id": .string(createdIDs[0].0), "revision": .int(createdIDs[0].1)], peer: peerA1)
            #expect(delResp.error == nil)
            let recreated = await call("schedule.create", params: [
                "name": .string("Self-Reclaimed"),
                "action_type": .string("message"),
                "text": .string("ok"),
                "every": .string("1m"),
            ], peer: peerA1)
            #expect(recreated.error == nil)

            // TC29: A1 tries messaging A2 -> DENIED!
            let crossAgent = await call("schedule.create", params: [
                "name": .string("Attack A2"),
                "action_type": .string("message"),
                "agent_id": .string(a2.agentID.rawValue),
                "text": .string("spoof"),
                "every": .string("5m"),
            ], peer: peerA1)
            #expect(crossAgent.error?.code == "permission_denied")

            // TC29: A1 tries creating Workflow -> DENIED!
            let wfAttempt = await call("schedule.create", params: [
                "name": .string("Attack WF"),
                "action_type": .string("workflow"),
                "definition_id": .string("11111111-1111-1111-1111-111111111111"),
                "room_id": .string(UUID().uuidString),
                "every": .string("5m"),
            ], peer: peerA1)
            #expect(wfAttempt.error?.code == "permission_denied")

            // TC29: Spoofing owner/pane/session/conversation params -> DENIED!
            let spoofParam = await call("schedule.create", params: [
                "name": .string("Spoof"),
                "action_type": .string("message"),
                "text": .string("hi"),
                "every": .string("5m"),
                "owner_scope": .string("operatorManaged"),
            ], peer: peerA1)
            #expect(spoofParam.error?.code == "permission_denied")

            // TC29: A1 tries escalating existing self schedule via `update` to target A2 or Workflow -> DENIED!
            let target = createdIDs[1]
            let escalateTarget = await call("schedule.update", params: [
                "id": .string(target.0),
                "revision": .int(target.1),
                "agent_id": .string(a2.agentID.rawValue),
            ], peer: peerA1)
            #expect(escalateTarget.error?.code == "permission_denied")

            let escalateWF = await call("schedule.update", params: [
                "id": .string(target.0),
                "revision": .int(target.1),
                "action_type": .string("workflow"),
                "definition_id": .string("11111111-1111-1111-1111-111111111111"),
                "room_id": .string(UUID().uuidString),
            ], peer: peerA1)
            #expect(escalateWF.error?.code == "permission_denied")

            // TC29: A2 cannot mutate A1's schedule, and A1 after switching conversations loses authority over old schedule!
            let a2Mutate = await call("schedule.disable", params: ["id": .string(target.0), "revision": .int(target.1)], peer: peerA2)
            #expect(a2Mutate.error?.code == "permission_denied")

            var a1NewConv = a1
            a1NewConv.conversationID = "conv-a1-new"
            let oldConvMutate = await call("schedule.disable", params: ["id": .string(target.0), "revision": .int(target.1)], peer: peerA1, caller: a1NewConv)
            #expect(oldConvMutate.error?.code == "permission_denied")

            // Operator CAN create and manage all schedules, while A1 cannot mutate Operator's schedule!
            let opCreate = await call("schedule.create", params: [
                "name": .string("Op Timer"),
                "action_type": .string("message"),
                "agent_id": .string(a2.agentID.rawValue),
                "text": .string("op"),
                "every": .string("5m"),
            ], peer: peerOperator)
            #expect(opCreate.error == nil)
            let opID = opCreate.result!["schedule"]!.objectValue!["id"]!.stringValue!
            let opRev = opCreate.result!["schedule"]!.objectValue!["revision"]!.intValue!
            let a1TouchOp = await call("schedule.delete", params: ["id": .string(opID), "revision": .int(opRev)], peer: peerA1)
            #expect(a1TouchOp.error?.code == "permission_denied")
        }

        // MARK: - TC30, TC31, TC32: Operator disabled, Orbie auto-review read-only on general schedule.*, remote bridge capability & auth

        @Test
        func tc30Tc31Tc32OperatorDisabledOrbieAutoReviewAndRemoteGate() async throws {
            let hostID = UUID()
            let (opPeer, _) = Self.makePeer(pid: 999)
            let (agentPeer, rt101) = Self.makePeer(pid: 101)
            let a1 = Self.makeInstance(hostID: hostID, pid: 101, runtimeID: rt101, conversationID: "conv-a1")
            let (_, service) = Self.makeService(hostID: hostID, instances: [a1])
            let snapshot = ManagedAgentProcessSnapshot(agents: [.init(processID: 101, runtimeID: rt101)])

            // TC30: Operator CLI disabled rejects writes, missing peer rejects writes.
            let disabledAuth = CLICallerAuthorizer(isOperatorCLIEnabled: { false }, managedAgents: { snapshot })
            let disabledResp = await AgentScheduleCLIService.handle(
                JSONRPCRequest(id: "1", method: "schedule.create", params: [
                    "name": .string("Blocked"),
                    "action_type": .string("message"),
                    "agent_id": .string(a1.agentID.rawValue),
                    "text": .string("hi"),
                    "every": .string("5m"),
                ]),
                peer: opPeer,
                authorizer: disabledAuth,
                isRemoteHost: false,
                resolveHostID: { hostID },
                perform: { cmd, scope in try await service.handle(cmd, ownerScope: scope) }
            )
            #expect(disabledResp.error?.code == "operator_disabled")

            let missingPeerResp = await AgentScheduleCLIService.handle(
                JSONRPCRequest(id: "2", method: "schedule.create", params: [
                    "name": .string("No Peer"),
                    "action_type": .string("message"),
                    "agent_id": .string(a1.agentID.rawValue),
                    "text": .string("hi"),
                    "every": .string("5m"),
                ]),
                peer: nil,
                authorizer: CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { snapshot }),
                isRemoteHost: false,
                resolveHostID: { hostID },
                perform: { cmd, scope in try await service.handle(cmd, ownerScope: scope) }
            )
            #expect(missingPeerResp.error?.code == "operator_only")

            // TC31: Orbie automatic review active blocks general `schedule.create` while allowing `schedule.list`!
            let activeAuth = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { snapshot })
            let reviewBlockedWrite = await AgentScheduleCLIService.handle(
                JSONRPCRequest(id: "3", method: "schedule.create", params: [
                    "name": .string("Review Bypass"),
                    "action_type": .string("message"),
                    "agent_id": .string(a1.agentID.rawValue),
                    "text": .string("bypass"),
                    "every": .string("5m"),
                ]),
                peer: agentPeer,
                authorizer: activeAuth,
                isRemoteHost: false,
                resolveHostID: { hostID },
                isOrbieAutoReviewActive: { _ in true },
                perform: { cmd, scope in try await service.handle(cmd, ownerScope: scope) }
            )
            #expect(reviewBlockedWrite.error?.code == "orbie_read_only")

            let reviewAllowedRead = await AgentScheduleCLIService.handle(
                JSONRPCRequest(id: "4", method: "schedule.list", params: [:]),
                peer: agentPeer,
                authorizer: activeAuth,
                isRemoteHost: false,
                resolveHostID: { hostID },
                isOrbieAutoReviewActive: { _ in true },
                perform: { cmd, scope in try await service.handle(cmd, ownerScope: scope) }
            )
            #expect(reviewAllowedRead.error == nil)

            // TC32: Remote `--host` rejects Agent writes (`operator_only`), and old Host H0 lacks capability!
            let remoteAgentWrite = await AgentScheduleCLIService.handle(
                JSONRPCRequest(id: "5", method: "schedule.create", params: [
                    "name": .string("Remote Agent"),
                    "action_type": .string("message"),
                    "agent_id": .string(a1.agentID.rawValue),
                    "text": .string("remote"),
                    "every": .string("5m"),
                ]),
                peer: agentPeer,
                authorizer: activeAuth,
                isRemoteHost: true,
                resolveHostID: { hostID },
                perform: { cmd, scope in try await service.handle(cmd, ownerScope: scope) }
            )
            #expect(remoteAgentWrite.error?.code == "operator_only")

            let oldHostState = SessionStateMessage(pairId: "h0", paneStates: [:])
            let newHostState = SessionStateMessage(pairId: "h2", paneStates: [:], agentScheduleVersion: AgentScheduleWire.version)
            #expect(CLIRemoteHostBridge.RemoteMethod.scheduleList.isSupported(by: oldHostState) == false)
            #expect(CLIRemoteHostBridge.RemoteMethod.scheduleCreate.isSupported(by: oldHostState) == false)
            #expect(CLIRemoteHostBridge.RemoteMethod.scheduleList.isSupported(by: newHostState) == true)
            #expect(CLIRemoteHostBridge.RemoteMethod.scheduleCreate.isSupported(by: newHostState) == true)
        }

        // MARK: - TC27 Live Unix Socket Kernel Peer Capture Proof

        @Test(.timeLimit(.minutes(1)))
        func tc27UnixSocketCapturesKernelPeerForScheduleMethods() async throws {
            try await withDependencies {
                $0[PluginIngressPeerClient.self] = .liveValue
            } operation: {
                let server = LiveAPISocketServer()
                let path = "/tmp/ctrlx-sched-peer-\(UUID().uuidString.prefix(8)).sock"
                await server.setRequestHandler { request, peer in
                    .init(id: request.id, result: [
                        "peer": peer?.processes.first.map { .int(Int($0.processID)) } ?? .null,
                        "claimed": request.params["process_id"] ?? .null,
                    ])
                }
                try await server.start(socketPath: path)
                defer { Task { await server.stop() } }

                for method in AgentScheduleCLIService.methods + ["orbie.schedules.list", "orbie.schedules.create"] {
                    let req = JSONRPCRequest(id: "sched-peer", method: method, params: ["process_id": .int(1)])
                    let resp = try await Task.detached { try Self.sendSocket(req, socketPath: path) }.value
                    #expect(resp.result?["peer"] == .int(Int(getpid())), "Expected kernel peer PID for \(method)")
                    #expect(resp.result?["claimed"] == .int(1))
                }
                await server.stop()
            }
        }

        private nonisolated static func sendSocket(_ request: JSONRPCRequest, socketPath: String) throws -> JSONRPCResponse {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            defer { close(fd) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = socketPath.utf8CString
            withUnsafeMutablePointer(to: &address.sun_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: bytes.count) {
                    for i in 0..<bytes.count { $0[i] = bytes[i] }
                }
            }
            let len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let ok = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, len)
                }
            }
            guard ok == 0 else { throw POSIXError(.ECONNREFUSED) }
            var payload = try JSONEncoder().encode(request)
            payload.append(UInt8(ascii: "\n"))
            _ = payload.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
            var received = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(fd, &buf, buf.count)
                if n <= 0 { break }
                received.append(buf, count: n)
                if received.contains(UInt8(ascii: "\n")) { break }
            }
            return try JSONDecoder().decode(JSONRPCResponse.self, from: received)
        }

        // MARK: - R7 & R19: Production ChatDrafts storage key & Relay schedule notification metadata

        @Test
        func r7ProductionChatDraftStorageKeyDetectedByAppCoordinator() throws {
            let hostID = UUID()
            let paneUUID = UUID()
            let instance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 2001,
                processRuntimeID: "rt-draft-check",
                workspacePane: WorkspacePaneIdentity(serverID: "srv-main", sessionID: UUID(), windowID: UUID(), paneID: paneUUID),
                paneID: "%7",
                conversationID: "conv-draft-check",
                displayName: "Draft Agent",
                workingDirectory: "/tmp/draft-repo",
                capabilities: AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )

            withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[HostIdentityClient.self].load = { hostID }
                $0[DeviceNameClient.self].current = { "Draft Host" }
            } operation: {
                let coordinator = AppCoordinator()
                #expect(coordinator.hasPendingLocalProjectAgentInput(for: instance) == false)

                let hostKey = "local:\(instance.hostID):\(instance.workspacePane.serverID):\(instance.workspacePane.paneID)"
                let convScope = "conversation:\(instance.pluginID):\(instance.conversationID)"
                let drafts = ChatDrafts(namespace: "agent.chat.draft.")
                drafts.setText("unsent chat message", host: hostKey, conversation: convScope)
                #expect(coordinator.hasPendingLocalProjectAgentInput(for: instance) == true)

                drafts.setText("", host: hostKey, conversation: convScope)
                #expect(coordinator.hasPendingLocalProjectAgentInput(for: instance) == false)

                drafts.setAttachments([ChatDraftAttachment(name: "clip.png", path: "/tmp/clip.png")], host: hostKey, conversation: convScope)
                #expect(coordinator.hasPendingLocalProjectAgentInput(for: instance) == true)

                drafts.setAttachments([], host: hostKey, conversation: convScope)
                #expect(coordinator.hasPendingLocalProjectAgentInput(for: instance) == false)
            }
        }

        @Test
        func r19TerminalNotificationContentPreservesScheduleTargetAndStableEventID() {
            let hostID = UUID()
            let scheduleID = UUID()
            let fireID = UUID()
            let target = AgentScheduleNotificationTarget(hostID: hostID, scheduleID: scheduleID, fireID: fireID)
            let eventID = "schedule:\(scheduleID.uuidString):\(fireID.uuidString):succeeded"
            let presentation = AgentNotificationPresentation(
                title: "Schedule Succeeded: Daily",
                body: "Message accepted",
                paneState: nil,
                eventType: "schedule.succeeded",
                schedule: target,
                stableEventID: eventID
            )
            let content = TerminalNotificationService.content(paneId: "system", notification: presentation, hostId: "pair-remote")
            #expect(AgentScheduleNotificationTarget(userInfo: content.userInfo) == target)
            #expect(content.userInfo["stableEventID"] as? String == eventID)
            #expect(content.userInfo["hostId"] as? String == "pair-remote")
        }

        // MARK: - R11-a & R7 (Round 2): Delegated Workflow reservation occupancy & real AgentMessageService pre-write draft validate

        @Test
        func r11aAndR7DelegatedReservationBlocksAvailabilityAndValidateBlocksPreWriteDraft() async throws {
            let hostID = UUID()
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r11a-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }

            let agent = Self.makeInstance(hostID: hostID, pid: 3001, runtimeID: "rt-r11a", conversationID: "conv-r11a")
            let gate = AgentWorkflowInputGate(now: { now })
            let msgStore = AgentMessageStore(directory: dir.appendingPathComponent("messages"))
            let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in [AgentWorkflowObservation(agent)] }
            let terminalWrites = LockIsolated(0)
            let writer = AgentInputWriter(
                gate: gate,
                inspect: { $0 },
                submit: { _, _, _, _, _ in
                    terminalWrites.withValue { $0 += 1 }
                }
            )
            let messages = AgentMessageService(
                store: msgStore,
                catalog: catalog,
                writer: writer,
                temporaryDirectory: dir.appendingPathComponent("input"),
                inspect: { $0 },
                occupied: { agentID in
                    if gate.isWorkflowReserved(agentID) {
                        return "This Agent is participating in a Workflow. Open Workflows or use its terminal to take over."
                    }
                    return nil
                },
                provider: { _ in nil },
                onFailure: { _ in }
            )

            // R11-a: Idle terminal + active Participant delegated workflow reservation -> availability reports busy!
            #expect(try await messages.availability(agent.agentID, following: agent, supportsRoleFollowUp: false) == nil)
            gate.reserveDelegatedWorkflowAgents(expiries: [agent.agentID: now.addingTimeInterval(600)], activeInvocations: [])
            let busyReason = try await messages.availability(agent.agentID, following: agent, supportsRoleFollowUp: false)
            #expect(busyReason != nil)
            gate.reserveDelegatedWorkflowAgents(expiries: [:], activeInvocations: [])
            #expect(try await messages.availability(agent.agentID, following: agent, supportsRoleFollowUp: false) == nil)

            // R7: Pre-write `validate` callback throwing `AgentSchedulePreWriteBusyError` prevents ALL terminal writes!
            let fireID = UUID()
            let draftFlag = LockIsolated<String?>(nil)
            let message = AgentMessage(id: fireID, instance: agent, text: "scheduled ping", now: now)
            try await messages.send(message, useNativeChat: false) {
                let reason = "Target Agent has an unsent local chat draft."
                draftFlag.setValue(reason)
                throw AgentSchedulePreWriteBusyError(reason)
            }
            #expect(terminalWrites.value == 0)
            #expect(draftFlag.value != nil)
            let stored = try #require(try await msgStore.message(fireID))
            #expect(stored.status == .failed)
            #expect(stored.nativeEvent == nil)
        }

        // MARK: - R7 & R11-a (Round 3): Writer reinspect-window Chat draft & post-preflight delegated occupancy honor deferRetry

        @Test
        func r7BeforeLaunchBlocksLateReinspectDraftAndR11aPostPreflightOccupancyDefers() async throws {
            let hostID = UUID()
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r7-r11a-r3-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }

            let agent = Self.makeInstance(hostID: hostID, pid: 3002, runtimeID: "rt-r7-r3", conversationID: "conv-r7-r3")
            let gate = AgentWorkflowInputGate(now: { now })
            let msgStore = AgentMessageStore(directory: dir.appendingPathComponent("messages"))
            let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in [AgentWorkflowObservation(agent)] }
            let terminalWrites = LockIsolated(0)
            let inspectCount = LockIsolated(0)
            let hostKey = "local:\(agent.hostID):\(agent.workspacePane.serverID):\(agent.workspacePane.paneID)"
            let convScope = "conversation:\(agent.pluginID):\(agent.conversationID)"

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[HostIdentityClient.self].load = { hostID }
                $0[DeviceNameClient.self].current = { "R7 Host" }
            } operation: {
                let coordinator = AppCoordinator()
                let drafts = ChatDrafts(namespace: "agent.chat.draft.")
                let writer = AgentInputWriter(
                    gate: gate,
                    inspect: { inst in
                        let call = inspectCount.withValue { n -> Int in
                            n += 1
                            return n
                        }
                        // R7 critical race: User types a local Chat draft during Writer's SECOND `inspect`
                        // (AFTER `validate()` already passed, while terminal stays `.ready` and generation unchanged!).
                        if call == 2 {
                            drafts.setText("late unsent chat draft", host: hostKey, conversation: convScope)
                        }
                        return inst
                    },
                    submit: { _, _, _, launch, _ in
                        try launch {
                            terminalWrites.withValue { $0 += 1 }
                        }
                    }
                )
                let messages = AgentMessageService(
                    store: msgStore,
                    catalog: catalog,
                    writer: writer,
                    temporaryDirectory: dir.appendingPathComponent("input"),
                    inspect: { $0 },
                    occupied: { agentID in
                        if gate.isWorkflowReserved(agentID) {
                            return "This Agent is participating in a Workflow. Open Workflows or use its terminal to take over."
                        }
                        return nil
                    },
                    provider: { _ in nil },
                    onFailure: { _ in }
                )

                // Subcase A (R7): Draft appears during Writer's second `inspect` -> synchronous `beforeLaunch` inside `gate.perform`
                // aborts BEFORE `launch` executes with ZERO terminal writes!
                let fireID = UUID()
                let preWriteBusy = LockIsolated<String?>(nil)
                let msg = AgentMessage(id: fireID, instance: agent, text: "scheduled ping", now: now)
                try await messages.send(
                    msg,
                    useNativeChat: false,
                    validate: {
                        if await MainActor.run(body: { coordinator.hasPendingLocalProjectAgentInput(for: agent) }) {
                            preWriteBusy.setValue("validate saw draft")
                            throw AgentSchedulePreWriteBusyError("validate saw draft")
                        }
                    },
                    beforeLaunch: {
                        if coordinator.hasPendingLocalProjectAgentInput(for: agent) {
                            let reason = "Target Agent has an unsent local chat draft."
                            preWriteBusy.setValue(reason)
                            throw AgentSchedulePreWriteBusyError(reason)
                        }
                    },
                    onPreWriteBusy: { preWriteBusy.setValue($0) }
                )
                #expect(inspectCount.value == 2)
                #expect(terminalWrites.value == 0)
                #expect(preWriteBusy.value == "Target Agent has an unsent local chat draft.")
                let stored = try #require(try await msgStore.message(fireID))
                #expect(stored.status == .failed)
                #expect(stored.nativeEvent == nil)

                // Clear draft before Subcase B.
                drafts.setText("", host: hostKey, conversation: convScope)
                inspectCount.setValue(10)

                // Subcase B (R11-a): Delegated workflow reservation installed AFTER schedule preflight succeeds
                // and right before `messages.send` -> `onPreWriteBusy` converts rejection to `AgentSchedulePreWriteBusyError`,
                // keeping schedule in `.deferredWaiting` until reservation clears, then delivering cleanly!
                let schedClock = LockIsolated(now)
                let injectLateReservation = LockIsolated(true)
                let schedStore = AgentScheduleStore(fileURL: dir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
                let scheduleService = AgentScheduleService(
                    store: schedStore,
                    now: { schedClock.value },
                    timeZone: { TimeZone(identifier: "Asia/Shanghai")! },
                    refreshInstances: { [agent] },
                    inspectInstance: { $0 },
                    checkMessageAvailability: { agentID, inst in
                        try await messages.availability(agentID, following: inst, supportsRoleFollowUp: false)
                    },
                    sendTrackedMessage: { id, inst, text in
                        if injectLateReservation.withValue({ v -> Bool in
                            let old = v
                            v = false
                            return old
                        }) {
                            gate.reserveDelegatedWorkflowAgents(expiries: [inst.agentID: now.addingTimeInterval(600)], activeInvocations: [])
                        }
                        let busyReason = LockIsolated<String?>(nil)
                        do {
                            try await messages.send(
                                AgentMessage(id: id, instance: inst, text: text, now: schedClock.value),
                                useNativeChat: false,
                                onPreWriteBusy: { busyReason.setValue($0) }
                            )
                        } catch {
                            if let reason = busyReason.value {
                                throw AgentSchedulePreWriteBusyError(reason)
                            }
                            throw error
                        }
                        if let reason = busyReason.value {
                            throw AgentSchedulePreWriteBusyError(reason)
                        }
                    },
                    lookupMessage: { id in try await msgStore.message(id) },
                    lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [agent], runs: []) },
                    startWorkflow: { _ in throw AgentScheduleError("unused") }
                )

                let sched = try await scheduleService.createSchedule(.init(
                    name: "Late Delegated Occupancy Defer",
                    trigger: .once(at: now.addingTimeInterval(60)),
                    action: .sendAgentMessage(agentID: agent.agentID, text: "ping"),
                    busyPolicy: .deferRetry(maxDelayMinutes: 5)
                ))
                schedClock.setValue(now.addingTimeInterval(60))
                await scheduleService.evaluateDueSchedules()

                // Must have deferred (NOT `.failed`) with zero terminal writes!
                #expect(terminalWrites.value == 0)
                let deferred = try #require(try await scheduleService.showSchedule(id: sched.id))
                #expect(deferred.inFlightFire?.phase == .deferredWaiting)
                #expect(deferred.enabled == true)
                #expect(deferred.lastRun == nil)

                // Release delegated reservation and advance 30s -> dispatches cleanly!
                gate.reserveDelegatedWorkflowAgents(expiries: [:], activeInvocations: [])
                schedClock.setValue(now.addingTimeInterval(90))
                await scheduleService.evaluateDueSchedules()
                #expect(terminalWrites.value == 1)
                let afterRetry = try #require(try await scheduleService.showSchedule(id: sched.id))
                #expect(afterRetry.inFlightFire?.phase == .dispatched)
            }
        }

        // MARK: - R2, R11-a, R11-b (Round 4): Shutdown during Writer reinspect, late terminal `.draft` defer, & message `beforeLaunch` deadline

        @Test
        func r2ShutdownDuringWriterReinspectR11aLateTerminalDraftAndR11bBeforeLaunchDeadline() async throws {
            let hostID = UUID()
            let baseNow = Date(timeIntervalSince1970: 1_800_000_000)

            // Subcase A (R2): `runNow` enters `messages.send`; Writer second `inspect` suspends while BOTH
            // `scheduleService.shutdown()` and `messages.shutdown()` run -> ZERO terminal writes!
            do {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r2-r4-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: dir) }
                let agent = Self.makeInstance(hostID: hostID, pid: 3101, runtimeID: "rt-r2-r4", conversationID: "conv-r2-r4")
                let gate = AgentWorkflowInputGate(now: { baseNow })
                let msgStore = AgentMessageStore(directory: dir.appendingPathComponent("messages"))
                let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in [AgentWorkflowObservation(agent)] }
                let terminalWrites = LockIsolated(0)
                let inspectCalls = LockIsolated(0)

                final class InspectGate: @unchecked Sendable {
                    let lock = NSLock()
                    var entered = false
                    var enteredCont: CheckedContinuation<Void, Never>?
                    var releaseCont: CheckedContinuation<Void, Never>?
                }
                let inspectGate = InspectGate()

                let writer = AgentInputWriter(
                    gate: gate,
                    inspect: { inst in
                        let n = inspectCalls.withValue { v -> Int in
                            v += 1
                            return v
                        }
                        if n == 2 {
                            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                                let e = inspectGate.lock.withLock {
                                    inspectGate.entered = true
                                    inspectGate.releaseCont = cont
                                    let c = inspectGate.enteredCont
                                    inspectGate.enteredCont = nil
                                    return c
                                }
                                e?.resume()
                            }
                        }
                        return inst
                    },
                    submit: { _, _, _, launch, _ in
                        try launch { terminalWrites.withValue { $0 += 1 } }
                    }
                )
                let messages = AgentMessageService(
                    store: msgStore,
                    catalog: catalog,
                    writer: writer,
                    temporaryDirectory: dir.appendingPathComponent("input"),
                    inspect: { $0 },
                    occupied: { _ in nil },
                    provider: { _ in nil },
                    onFailure: { _ in }
                )
                let schedStore = AgentScheduleStore(fileURL: dir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
                let schedRef = LockIsolated<AgentScheduleService?>(nil)
                let scheduleService = AgentScheduleService(
                    store: schedStore,
                    now: { baseNow },
                    timeZone: { TimeZone(identifier: "Asia/Shanghai")! },
                    refreshInstances: { [agent] },
                    inspectInstance: { $0 },
                    checkMessageAvailability: { _, _ in nil },
                    sendTrackedMessage: { id, inst, text in
                        try await messages.send(
                            AgentMessage(id: id, instance: inst, text: text, now: baseNow),
                            useNativeChat: false,
                            validate: {
                                if schedRef.value?.isShuttingDown == true {
                                    throw CancellationError()
                                }
                            },
                            beforeLaunch: {
                                if schedRef.value?.isShuttingDown == true {
                                    throw CancellationError()
                                }
                            }
                        )
                    },
                    lookupMessage: { id in try await msgStore.message(id) },
                    lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [agent], runs: []) },
                    startWorkflow: { _ in throw AgentScheduleError("unused") }
                )
                schedRef.setValue(scheduleService)

                let sched = try await scheduleService.createSchedule(.init(
                    name: "RunNow Writer Shutdown",
                    trigger: .once(at: baseNow.addingTimeInterval(600)),
                    action: .sendAgentMessage(agentID: agent.agentID, text: "stop me")
                ))
                let runTask = Task {
                    try? await scheduleService.runNow(id: sched.id, expectedRevision: sched.revision)
                }
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let already = inspectGate.lock.withLock {
                        if inspectGate.entered { return true }
                        inspectGate.enteredCont = cont
                        return false
                    }
                    if already { cont.resume() }
                }
                // Shut down both services in production order while Writer's second `inspect` is suspended!
                await scheduleService.shutdown()
                await messages.shutdown()
                let rel = inspectGate.lock.withLock {
                    let c = inspectGate.releaseCont
                    inspectGate.releaseCont = nil
                    return c
                }
                rel?.resume()
                _ = await runTask.value
                #expect(inspectCalls.value == 2)
                #expect(terminalWrites.value == 0)
            }

            // Subcase B (R11-a): Preflight sees `.ready`; Writer's second `inspect` sees `.draft` -> `isTransientBusy`
            // defers via `.deferRetry` with ZERO terminal writes, then delivers ONCE after returning `.ready`!
            do {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r11a-draft-r4-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: dir) }
                let agent = Self.makeInstance(hostID: hostID, pid: 3102, runtimeID: "rt-r11a-r4", conversationID: "conv-r11a-r4")
                let clk = LockIsolated(baseNow)
                let gate = AgentWorkflowInputGate(now: { clk.value })
                let msgStore = AgentMessageStore(directory: dir.appendingPathComponent("messages"))
                let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in [AgentWorkflowObservation(agent)] }
                let terminalWrites = LockIsolated(0)
                let inspectCalls = LockIsolated(0)

                let writer = AgentInputWriter(
                    gate: gate,
                    inspect: { inst in
                        let n = inspectCalls.withValue { v -> Int in
                            v += 1
                            return v
                        }
                        if n == 2 {
                            var drafted = inst
                            drafted.readiness = .draft
                            return drafted
                        }
                        return inst
                    },
                    submit: { _, _, _, launch, _ in
                        try launch { terminalWrites.withValue { $0 += 1 } }
                    }
                )
                let messages = AgentMessageService(
                    store: msgStore,
                    catalog: catalog,
                    writer: writer,
                    temporaryDirectory: dir.appendingPathComponent("input"),
                    inspect: { $0 },
                    occupied: { _ in nil },
                    provider: { _ in nil },
                    onFailure: { _ in }
                )
                let schedStore = AgentScheduleStore(fileURL: dir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
                let scheduleService = AgentScheduleService(
                    store: schedStore,
                    now: { clk.value },
                    timeZone: { TimeZone(identifier: "Asia/Shanghai")! },
                    refreshInstances: { [agent] },
                    inspectInstance: { $0 },
                    checkMessageAvailability: { _, _ in nil },
                    sendTrackedMessage: { id, inst, text in
                        let busyReason = LockIsolated<String?>(nil)
                        try await messages.send(
                            AgentMessage(id: id, instance: inst, text: text, now: clk.value),
                            useNativeChat: false,
                            validate: {},
                            onPreWriteBusy: { busyReason.setValue($0) }
                        )
                        if let reason = busyReason.value {
                            throw AgentSchedulePreWriteBusyError(reason)
                        }
                    },
                    lookupMessage: { id in try await msgStore.message(id) },
                    lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [agent], runs: []) },
                    startWorkflow: { _ in throw AgentScheduleError("unused") }
                )

                let sched = try await scheduleService.createSchedule(.init(
                    name: "Late Terminal Draft Defer",
                    trigger: .once(at: baseNow.addingTimeInterval(60)),
                    action: .sendAgentMessage(agentID: agent.agentID, text: "hello"),
                    busyPolicy: .deferRetry(maxDelayMinutes: 5)
                ))
                clk.setValue(baseNow.addingTimeInterval(60))
                await scheduleService.evaluateDueSchedules()

                #expect(inspectCalls.value == 2)
                #expect(terminalWrites.value == 0)
                let deferred = try #require(try await scheduleService.showSchedule(id: sched.id))
                #expect(deferred.inFlightFire?.phase == .deferredWaiting)
                #expect(deferred.enabled == true)
                #expect(deferred.lastRun == nil)

                // Next tick: terminal is `.ready` -> dispatches ONCE!
                clk.setValue(baseNow.addingTimeInterval(90))
                await scheduleService.evaluateDueSchedules()
                #expect(terminalWrites.value == 1)
                let dispatched = try #require(try await scheduleService.showSchedule(id: sched.id))
                #expect(dispatched.inFlightFire?.phase == .dispatched)
            }

            // Subcase C (R11-b): Deferred message claimed at T+299s; Writer inspect advances clock past 5m deadline
            // -> `beforeLaunch` checks `AgentScheduleService.activeDeferDeadline`, aborts with ZERO writes, settles `.skipped`!
            do {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r11b-msg-r4-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: dir) }
                let clk = LockIsolated(baseNow)
                let initialAgent = Self.makeInstance(hostID: hostID, pid: 3103, runtimeID: "rt-r11b-r4", conversationID: "conv-r11b-r4")
                let agentState = LockIsolated(initialAgent)
                agentState.withValue { $0.readiness = .busy }
                let gate = AgentWorkflowInputGate(now: { clk.value })
                let msgStore = AgentMessageStore(directory: dir.appendingPathComponent("messages"))
                let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in [AgentWorkflowObservation(agentState.value)] }
                let terminalWrites = LockIsolated(0)

                let writer = AgentInputWriter(
                    gate: gate,
                    inspect: { inst in
                        // Simulate inspect latency crossing the 5-minute defer deadline (T+359 -> T+361).
                        clk.withValue { $0 = $0.addingTimeInterval(2) }
                        return inst
                    },
                    submit: { _, _, _, launch, _ in
                        try launch { terminalWrites.withValue { $0 += 1 } }
                    }
                )
                let messages = AgentMessageService(
                    store: msgStore,
                    catalog: catalog,
                    writer: writer,
                    temporaryDirectory: dir.appendingPathComponent("input"),
                    inspect: { $0 },
                    occupied: { _ in nil },
                    provider: { _ in nil },
                    onFailure: { _ in }
                )
                let schedStore = AgentScheduleStore(fileURL: dir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
                let scheduleService = AgentScheduleService(
                    store: schedStore,
                    now: { clk.value },
                    timeZone: { TimeZone(identifier: "Asia/Shanghai")! },
                    refreshInstances: { [agentState.value] },
                    inspectInstance: { $0 },
                    checkMessageAvailability: { _, _ in nil },
                    sendTrackedMessage: { id, inst, text in
                        let busyReason = LockIsolated<String?>(nil)
                        try await messages.send(
                            AgentMessage(id: id, instance: inst, text: text, now: clk.value),
                            useNativeChat: false,
                            beforeLaunch: {
                                if let deadline = AgentScheduleService.activeDeferDeadline, clk.value >= deadline {
                                    let reason = "Deferred retry window expired."
                                    busyReason.setValue(reason)
                                    throw AgentSchedulePreWriteBusyError(reason)
                                }
                            },
                            onPreWriteBusy: { busyReason.setValue($0) }
                        )
                        if let reason = busyReason.value {
                            throw AgentSchedulePreWriteBusyError(reason)
                        }
                    },
                    lookupMessage: { id in try await msgStore.message(id) },
                    lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [agentState.value], runs: []) },
                    startWorkflow: { _ in throw AgentScheduleError("unused") }
                )

                let sched = try await scheduleService.createSchedule(.init(
                    name: "Message BeforeLaunch Deadline",
                    trigger: .once(at: baseNow.addingTimeInterval(60)),
                    action: .sendAgentMessage(agentID: agentState.value.agentID, text: "expired"),
                    busyPolicy: .deferRetry(maxDelayMinutes: 5)
                ))
                // Due at T+60 while busy -> deferred (deadline T+360).
                clk.setValue(baseNow.addingTimeInterval(60))
                await scheduleService.evaluateDueSchedules()
                #expect(try await scheduleService.showSchedule(id: sched.id)?.inFlightFire?.phase == .deferredWaiting)

                // At T+359 (299s), Agent becomes ready -> claimed, then Writer inspect crosses T+361 -> beforeLaunch aborts!
                agentState.withValue { $0.readiness = .ready }
                clk.setValue(baseNow.addingTimeInterval(359))
                await scheduleService.evaluateDueSchedules()

                #expect(terminalWrites.value == 0)
                let after = try #require(try await scheduleService.showSchedule(id: sched.id))
                #expect(after.inFlightFire == nil)
                #expect(after.lastRun?.outcome == .skipped)
            }

            // Subcase D (R11-a Round 5): Both Writer inspects see `.ready`, then final tmux capture inside
            // `submitWorkflowInput` rejects with `AgentWorkflowError(terminalInputChangedBeforeSubmissionMessage)`
            // -> treated as transient pre-write busy, zero writes, enters `.deferredWaiting`, succeeds once clear!
            do {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r11a-tmux-r5-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: dir) }
                let agent = Self.makeInstance(hostID: hostID, pid: 3104, runtimeID: "rt-r11a-tmux-r5", conversationID: "conv-r11a-tmux-r5")
                let clk = LockIsolated(baseNow)
                let gate = AgentWorkflowInputGate(now: { clk.value })
                let msgStore = AgentMessageStore(directory: dir.appendingPathComponent("messages"))
                let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in [AgentWorkflowObservation(agent)] }
                let terminalWrites = LockIsolated(0)
                let rejectFirstSubmit = LockIsolated(true)

                let writer = AgentInputWriter(
                    gate: gate,
                    inspect: { $0 },
                    submit: { _, _, _, launch, _ in
                        if rejectFirstSubmit.withValue({ v -> Bool in
                            let old = v
                            v = false
                            return old
                        }) {
                            throw AgentWorkflowError(AgentWorkflowInputGate.terminalInputChangedBeforeSubmissionMessage)
                        }
                        try launch { terminalWrites.withValue { $0 += 1 } }
                    }
                )
                let messages = AgentMessageService(
                    store: msgStore,
                    catalog: catalog,
                    writer: writer,
                    temporaryDirectory: dir.appendingPathComponent("input"),
                    inspect: { $0 },
                    occupied: { _ in nil },
                    provider: { _ in nil },
                    onFailure: { _ in }
                )
                let schedStore = AgentScheduleStore(fileURL: dir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
                let scheduleService = AgentScheduleService(
                    store: schedStore,
                    now: { clk.value },
                    timeZone: { TimeZone(identifier: "Asia/Shanghai")! },
                    refreshInstances: { [agent] },
                    inspectInstance: { $0 },
                    checkMessageAvailability: { _, _ in nil },
                    sendTrackedMessage: { id, inst, text in
                        let busyReason = LockIsolated<String?>(nil)
                        try await messages.send(
                            AgentMessage(id: id, instance: inst, text: text, now: clk.value),
                            useNativeChat: false,
                            validate: {},
                            onPreWriteBusy: { busyReason.setValue($0) }
                        )
                        if let reason = busyReason.value {
                            throw AgentSchedulePreWriteBusyError(reason)
                        }
                    },
                    lookupMessage: { id in try await msgStore.message(id) },
                    lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [agent], runs: []) },
                    startWorkflow: { _ in throw AgentScheduleError("unused") }
                )

                let sched = try await scheduleService.createSchedule(.init(
                    name: "Final Tmux Capture Busy Defer",
                    trigger: .once(at: baseNow.addingTimeInterval(60)),
                    action: .sendAgentMessage(agentID: agent.agentID, text: "hello"),
                    busyPolicy: .deferRetry(maxDelayMinutes: 5)
                ))
                clk.setValue(baseNow.addingTimeInterval(60))
                await scheduleService.evaluateDueSchedules()

                #expect(terminalWrites.value == 0)
                let deferred = try #require(try await scheduleService.showSchedule(id: sched.id))
                #expect(deferred.inFlightFire?.phase == .deferredWaiting)
                #expect(deferred.enabled == true)
                #expect(deferred.lastRun == nil)

                clk.setValue(baseNow.addingTimeInterval(90))
                await scheduleService.evaluateDueSchedules()
                #expect(terminalWrites.value == 1)
                let dispatched = try #require(try await scheduleService.showSchedule(id: sched.id))
                #expect(dispatched.inFlightFire?.phase == .dispatched)
            }

            // Subcase E (R11-a Round 6 & 7): Routes through REAL `TmuxService.submitWorkflowInput` + `ProcessRunner.runWithLaunch`
            // returning `AgentWorkflowTmuxSubmission.rejection` (zero bytes pasted -> production `isTransientBusy: true`):
            // verifies both `.deferRetry` (recovers cleanly once tmux accepts) AND `.skip` (records `.skipped` with zero writes)!
            for policy in [AgentScheduleBusyPolicy.deferRetry(maxDelayMinutes: 5), AgentScheduleBusyPolicy.skip] {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r11a-ifshell-r7-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: dir) }
                let agent = AgentWorkflowInstance(
                    hostID: hostID,
                    pluginID: "codex",
                    processID: 3105,
                    processRuntimeID: "rt-r11a-ifshell-r7",
                    workspacePane: WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                    paneID: "%3105",
                    conversationID: "conv-r11a-ifshell-r7",
                    displayName: "Agent 3105",
                    workingDirectory: "/work/app",
                    capabilities: AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024),
                    readiness: .ready
                )
                let clk = LockIsolated(baseNow)
                let gate = AgentWorkflowInputGate(now: { clk.value })
                let msgStore = AgentMessageStore(directory: dir.appendingPathComponent("messages"))
                let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in [AgentWorkflowObservation(agent)] }
                let pastedBytes = LockIsolated(0)
                let rejectFirstPaste = LockIsolated(true)
                let composer = AgentWorkflowComposer(prompt: "› ")
                let capturePayload = ["80", "2", "2", "0", "1", "1", "0", "codex"].joined(separator: "\u{1f}") + "\n› \n"

                try await withDependencies {
                    $0[PreferencesService.self] = .inMemory()
                    $0[SecretsService.self] = .inMemory()
                    $0[LoginItemService.self] = .previewValue
                    $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                    $0[HostIdentityClient.self].load = { hostID }
                    $0[DeviceNameClient.self].current = { "R11a Host" }
                    $0[ProcessRunner.self].run = { _, arguments, _, _ in
                        if arguments.joined(separator: " ").contains("capture-pane") {
                            return .init(exitCode: 0, stdout: Data(capturePayload.utf8), stderr: Data())
                        }
                        return .init(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                    $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                        let rejected = rejectFirstPaste.withValue { v -> Bool in
                            let old = v
                            v = false
                            return old
                        }
                        if rejected {
                            try await launch {}
                            return .init(exitCode: 0, stdout: Data((AgentWorkflowTmuxSubmission.rejection + "\n").utf8), stderr: Data())
                        }
                        try await launch { pastedBytes.withValue { $0 += 1 } }
                        return .init(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                } operation: {
                    let settings = AppSettings()
                    settings.tmuxPath = "/bin/sh"
                    let coordinator = AppCoordinator(settings: settings)
                    coordinator.windowManager.setPaneStatesForPreview([
                        PaneState(
                            paneId: agent.paneID,
                            sessionName: "work",
                            tmuxWindowId: "@1",
                            currentPath: agent.workingDirectory,
                            workspaceIdentity: agent.workspacePane
                        ),
                    ])
                    let writer = AgentInputWriter(
                        gate: gate,
                        inspect: { $0 },
                        submit: { inst, file, images, launch, imagesReady in
                            try await coordinator.tmuxService.submitWorkflowInput(
                                inst,
                                file: file,
                                images: images,
                                composer: composer,
                                requireIdleFooter: true,
                                imagesReady: imagesReady,
                                launch: launch
                            )
                        }
                    )
                    let messages = AgentMessageService(
                        store: msgStore,
                        catalog: catalog,
                        writer: writer,
                        temporaryDirectory: dir.appendingPathComponent("input"),
                        inspect: { $0 },
                        occupied: { _ in nil },
                        provider: { _ in nil },
                        onFailure: { _ in }
                    )
                    let schedStore = AgentScheduleStore(fileURL: dir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
                    let scheduleService = AgentScheduleService(
                        store: schedStore,
                        now: { clk.value },
                        timeZone: { TimeZone(identifier: "Asia/Shanghai")! },
                        refreshInstances: { [agent] },
                        inspectInstance: { $0 },
                        checkMessageAvailability: { _, _ in nil },
                        sendTrackedMessage: { id, inst, text in
                            let busyReason = LockIsolated<String?>(nil)
                            try await messages.send(
                                AgentMessage(id: id, instance: inst, text: text, now: clk.value),
                                useNativeChat: false,
                                validate: {},
                                onPreWriteBusy: { busyReason.setValue($0) }
                            )
                            if let reason = busyReason.value {
                                throw AgentSchedulePreWriteBusyError(reason)
                            }
                        },
                        lookupMessage: { id in try await msgStore.message(id) },
                        lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [agent], runs: []) },
                        startWorkflow: { _ in throw AgentScheduleError("unused") }
                    )

                    let sched = try await scheduleService.createSchedule(.init(
                        name: "Tmux If-Shell Rejection",
                        trigger: .once(at: baseNow.addingTimeInterval(60)),
                        action: .sendAgentMessage(agentID: agent.agentID, text: "hello"),
                        busyPolicy: policy
                    ))
                    clk.setValue(baseNow.addingTimeInterval(60))
                    await scheduleService.evaluateDueSchedules()

                    #expect(pastedBytes.value == 0)
                    let afterFirst = try #require(try await scheduleService.showSchedule(id: sched.id))
                    if case .deferRetry = policy {
                        #expect(afterFirst.inFlightFire?.phase == .deferredWaiting)
                        #expect(afterFirst.enabled == true)
                        #expect(afterFirst.lastRun == nil)

                        clk.setValue(baseNow.addingTimeInterval(90))
                        await scheduleService.evaluateDueSchedules()
                        #expect(pastedBytes.value == 1)
                        let afterRetry = try #require(try await scheduleService.showSchedule(id: sched.id))
                        #expect(afterRetry.inFlightFire?.phase == .dispatched)
                    } else {
                        #expect(afterFirst.inFlightFire == nil)
                        #expect(afterFirst.lastRun?.outcome == .skipped)
                    }
                }
            }
        }

        // MARK: - R9-a (Round 4): Real WorkspaceRoomStore cached cross-Host room with unavailable authoritative refresh defers instead of failing

        @Test
        func r9aRealWorkspaceRoomStoreCrossHostUnavailableCacheDefersInsteadOfFailing() async throws {
            let hostID = UUID()
            let remoteHostID = UUID()
            let roomID = UUID()
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r9a-store-r4-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }

            let localDev = Self.makeInstance(hostID: hostID, pid: 3201, runtimeID: "rt-local-dev", conversationID: "conv-local-dev", directory: "/work/shared")
            let remoteRev = Self.makeInstance(hostID: remoteHostID, pid: 3202, runtimeID: "rt-remote-rev", conversationID: "conv-remote-rev", directory: "/work/shared")
            let roomSnapshot = WorkspaceRoomsSnapshot(
                revision: 1,
                rooms: [
                    WorkspaceRoom(
                        id: roomID,
                        name: "Cross-Host Room",
                        revision: 1,
                        members: [
                            WorkspaceRoomMember(hostID: hostID, paneID: localDev.workspacePane.paneID),
                            WorkspaceRoomMember(hostID: remoteHostID, paneID: remoteRev.workspacePane.paneID),
                        ]
                    ),
                ]
            )
            let roomUnavailable = LockIsolated(false)
            let transport = WorkspaceRoomHostTransport { _ in
                if roomUnavailable.value {
                    throw WorkspaceRoomError(code: .unavailable, message: "Room service temporarily unavailable.")
                }
                return WorkspaceRoomsResponse(hostID: hostID, snapshot: roomSnapshot)
            }

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[HostIdentityClient.self].load = { hostID }
                $0[DeviceNameClient.self].current = { "Coordinator Host" }
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.workspaceRoomStore.configureTransports(localHost: transport, remoteHostProvider: { _ in nil })
                coordinator.workspaceRoomStore.configureSource(.localHost(hostID: hostID))
                // Seed valid authoritative Room cache first!
                let seeded = await coordinator.workspaceRoomStore.refresh(forceFresh: true)
                #expect(seeded?.room(id: roomID) != nil)
                #expect(coordinator.workspaceRoomStore.room(id: roomID) != nil)

                let feature = AgentWorkflowScenario.feature
                let clk = LockIsolated(now)
                let wfStarted = LockIsolated(0)
                let schedStore = AgentScheduleStore(fileURL: dir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
                let service = AgentScheduleService(
                    store: schedStore,
                    now: { clk.value },
                    timeZone: { TimeZone(identifier: "Asia/Shanghai")! },
                    refreshInstances: { [localDev] },
                    inspectInstance: { $0 },
                    checkMessageAvailability: { _, _ in nil },
                    sendTrackedMessage: { _, _, _ in },
                    lookupMessage: { _ in nil },
                    lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [localDev], runs: []) },
                    resolveRoomCatalog: { _ in [localDev, remoteRev] },
                    verifyRoomMembership: { targetRoomID, agentIDs, requiresFresh in
                        let members = agentIDs.map { WorkspaceRoomMember(hostID: $0.hostID, paneID: $0.paneID) }
                        try await coordinator.verifyScheduleRoomMembership(
                            roomID: targetRoomID,
                            members: members,
                            requiresFreshAuthoritative: requiresFresh
                        )
                    },
                    startWorkflow: { req in
                        wfStarted.withValue { $0 += 1 }
                        let def = try feature.builtInDefinition(hostID: hostID)
                        return AgentWorkflowRun(
                            id: req.requestID,
                            definition: def,
                            instances: [localDev, remoteRev],
                            createdAt: clk.value,
                            authorizationExpiresAt: req.authorizationExpiresAt
                        )
                    }
                )

                let sched = try await service.createSchedule(.init(
                    name: "Cross-Host Room Guard",
                    trigger: .once(at: now.addingTimeInterval(60)),
                    action: .startWorkflow(
                        definitionID: feature.presetID,
                        roomID: roomID,
                        roleBindings: [feature.leadRoleID: localDev.target, feature.reviewerRoleID: remoteRev.target]
                    ),
                    busyPolicy: .deferRetry(maxDelayMinutes: 5)
                ))

                // Authoritative Room list becomes `.unavailable`, while valid cache AND remote Participant remain available!
                roomUnavailable.setValue(true)
                clk.setValue(now.addingTimeInterval(60))
                await service.evaluateDueSchedules()

                // MUST NOT accept stale cache or burn the one-shot as `.failed`; enters `.deferredWaiting` & stays enabled!
                #expect(wfStarted.value == 0)
                let deferred = try #require(try await service.showSchedule(id: sched.id))
                #expect(deferred.inFlightFire?.phase == .deferredWaiting)
                #expect(deferred.enabled == true)
                #expect(deferred.needsReconfirmation == false)
                #expect(deferred.lastRun == nil)

                // Authoritative Room list recovers -> starts ONCE and succeeds!
                roomUnavailable.setValue(false)
                clk.setValue(now.addingTimeInterval(90))
                await service.evaluateDueSchedules()
                #expect(wfStarted.value == 1)
                let done = try #require(try await service.showSchedule(id: sched.id))
                #expect(done.inFlightFire == nil)
                #expect(done.lastRun?.outcome == .succeeded)
                #expect(done.enabled == false)
            }
        }

        // MARK: - F2 (TC32 / TC36): Remote `--host` bridge & `--host local` for all 9 schedule.* methods

        @Test
        func f2RemoteHostBridgeAndLocalHostParameterHandlingForAllScheduleMethods() async throws {
            let remoteHostID = UUID()
            let localHostID = UUID()
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-f2-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }

            let remoteAgent = Self.makeInstance(hostID: remoteHostID, pid: 4101, runtimeID: "rt-remote", conversationID: "conv-remote")
            let remoteStore = AgentScheduleStore(fileURL: dir.appendingPathComponent("remote-schedules.json"), hostID: remoteHostID)
            let sentCount = LockIsolated(0)
            let remoteService = AgentScheduleService(
                store: remoteStore,
                now: { Date(timeIntervalSince1970: 1_800_000_000) },
                timeZone: { TimeZone(identifier: "Asia/Shanghai")! },
                refreshInstances: { [remoteAgent] },
                inspectInstance: { $0 },
                checkMessageAvailability: { _, _ in nil },
                sendTrackedMessage: { _, _, _ in sentCount.withValue { $0 += 1 } },
                lookupMessage: { _ in nil },
                lookupWorkflowArchive: { AgentWorkflowArchive(hostID: remoteHostID, definitions: [], instances: [remoteAgent], runs: []) },
                startWorkflow: { _ in throw AgentScheduleError("unused") }
            )

            let (operatorPeer, _) = Self.makePeer(pid: 9999)
            let (agentPeer, rt4101) = Self.makePeer(pid: 4101)
            let snapshot = ManagedAgentProcessSnapshot(agents: [.init(processID: 4101, runtimeID: rt4101)])
            let authorizer = CLICallerAuthorizer(
                isOperatorCLIEnabled: { true },
                managedAgents: { snapshot }
            )
            let remoteState = SessionStateMessage(
                pairId: "pair-h2",
                paneStates: [:],
                agentWorkflowVersion: AgentWorkflowWire.version,
                agentScheduleVersion: AgentScheduleWire.version
            )
            let transport = CLIRemoteHostBridge.Transport(
                pairID: "pair-h2",
                hostName: "Remote Mac",
                state: remoteState,
                hasReceivedState: { true },
                rooms: { [] },
                roomNamed: { _ in nil },
                windows: { [] },
                panes: { [] },
                paneState: { _ in nil },
                projects: { [] },
                sendCommand: { commandType, _, _ in
                    switch commandType {
                    case let .manageAgentSchedules(spec):
                        let resp = try await remoteService.handle(spec, ownerScope: .operatorManaged)
                        return CommandResponseMessage(commandId: UUID(), success: true, agentSchedule: resp)
                    case .manageAgentWorkflows:
                        var wfResp = AgentWorkflowResponse(hostID: remoteHostID)
                        wfResp.definitions = .init(items: [], nextOffset: nil)
                        return CommandResponseMessage(
                            commandId: UUID(),
                            success: true,
                            agentWorkflow: wfResp
                        )
                    default:
                        return CommandResponseMessage(commandId: UUID(), success: false, error: "Unsupported")
                    }
                },
                submitAgentResponse: { _, _, _, _ in false }
            )

            // 1. All 9 schedule.* methods succeed via CLIRemoteHostBridge with "host": "pair-h2" in params.
            let listResp = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "r1", method: "schedule.list", params: ["host": .string("pair-h2")]),
                transport: transport,
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(listResp.error == nil, "\(listResp.error?.message ?? "")")
            #expect(listResp.result?["host"]?.stringValue == "pair-h2")

            let createResp = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "r2", method: "schedule.create", params: [
                    "host": .string("pair-h2"),
                    "name": .string("Remote Daily"),
                    "action_type": .string("message"),
                    "agent_id": .string(remoteAgent.agentID.rawValue),
                    "text": .string("Remote hello"),
                    "every": .string("15m"),
                ]),
                transport: transport,
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(createResp.error == nil, "\(createResp.error?.message ?? "")")
            #expect(createResp.result?["host"]?.stringValue == "pair-h2")
            guard case let .object(createdObj)? = createResp.result?["schedule"],
                  let schedID = createdObj["id"]?.stringValue,
                  let rev1 = createdObj["revision"]?.intValue else {
                Issue.record("Missing remote schedule payload")
                return
            }

            let showResp = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "r3", method: "schedule.show", params: ["host": .string("pair-h2"), "id": .string(schedID)]),
                transport: transport,
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(showResp.error == nil, "\(showResp.error?.message ?? "")")
            #expect(showResp.result?["host"]?.stringValue == "pair-h2")

            let updateResp = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "r4", method: "schedule.update", params: [
                    "host": .string("pair-h2"),
                    "id": .string(schedID),
                    "revision": .int(rev1),
                    "name": .string("Remote Daily v2"),
                ]),
                transport: transport,
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(updateResp.error == nil, "\(updateResp.error?.message ?? "")")
            guard case let .object(updatedObj)? = updateResp.result?["schedule"],
                  let rev2 = updatedObj["revision"]?.intValue else {
                Issue.record("Missing remote updated schedule")
                return
            }

            let disableResp = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "r5", method: "schedule.disable", params: [
                    "host": .string("pair-h2"),
                    "id": .string(schedID),
                    "revision": .int(rev2),
                ]),
                transport: transport,
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(disableResp.error == nil, "\(disableResp.error?.message ?? "")")
            guard case let .object(disabledObj)? = disableResp.result?["schedule"],
                  let rev3 = disabledObj["revision"]?.intValue else {
                Issue.record("Missing remote disabled schedule")
                return
            }

            let enableResp = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "r6", method: "schedule.enable", params: [
                    "host": .string("pair-h2"),
                    "id": .string(schedID),
                    "revision": .int(rev3),
                ]),
                transport: transport,
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(enableResp.error == nil, "\(enableResp.error?.message ?? "")")
            guard case let .object(enabledObj)? = enableResp.result?["schedule"],
                  let rev4 = enabledObj["revision"]?.intValue else {
                Issue.record("Missing remote enabled schedule")
                return
            }

            let runNowResp = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "r7", method: "schedule.run_now", params: [
                    "host": .string("pair-h2"),
                    "id": .string(schedID),
                    "revision": .int(rev4),
                ]),
                transport: transport,
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(runNowResp.error == nil, "\(runNowResp.error?.message ?? "")")
            #expect(sentCount.value == 1)

            let historyResp = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "r8", method: "schedule.history", params: ["host": .string("pair-h2"), "id": .string(schedID)]),
                transport: transport,
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(historyResp.error == nil, "\(historyResp.error?.message ?? "")")

            let refreshedShow = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "r8b", method: "schedule.show", params: ["host": .string("pair-h2"), "id": .string(schedID)]),
                transport: transport,
                peer: operatorPeer,
                authorizer: authorizer
            )
            guard case let .object(latestObj)? = refreshedShow.result?["schedule"],
                  let latestRev = latestObj["revision"]?.intValue else {
                Issue.record("Missing refreshed remote schedule")
                return
            }

            let deleteResp = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "r9", method: "schedule.delete", params: [
                    "host": .string("pair-h2"),
                    "id": .string(schedID),
                    "revision": .int(latestRev),
                ]),
                transport: transport,
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(deleteResp.error == nil, "\(deleteResp.error?.message ?? "")")

            // 2. Remote bridge preserves Tier 3A guard for Agent callers (operator_only, not invalid_params).
            let remoteAgentDenied = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "r10", method: "schedule.create", params: [
                    "host": .string("pair-h2"),
                    "name": .string("Agent Remote Denied"),
                    "action_type": .string("message"),
                    "agent_id": .string(remoteAgent.agentID.rawValue),
                    "text": .string("nope"),
                    "every": .string("5m"),
                ]),
                transport: transport,
                peer: agentPeer,
                authorizer: authorizer
            )
            #expect(remoteAgentDenied.error?.code == "operator_only")

            // 3. Sibling local `--host local` succeeds while invalid local `host` parameter is still rejected.
            let localAgent = Self.makeInstance(hostID: localHostID, pid: 4102, runtimeID: "rt-local", conversationID: "conv-local")
            let localStore = AgentScheduleStore(fileURL: dir.appendingPathComponent("local-schedules.json"), hostID: localHostID)
            let localService = AgentScheduleService(
                store: localStore,
                now: { Date(timeIntervalSince1970: 1_800_000_000) },
                timeZone: { TimeZone(identifier: "Asia/Shanghai")! },
                refreshInstances: { [localAgent] },
                inspectInstance: { $0 },
                checkMessageAvailability: { _, _ in nil },
                sendTrackedMessage: { _, _, _ in },
                lookupMessage: { _ in nil },
                lookupWorkflowArchive: { AgentWorkflowArchive(hostID: localHostID, definitions: [], instances: [localAgent], runs: []) },
                startWorkflow: { _ in throw AgentScheduleError("unused") }
            )
            let localExplicitHost = await AgentScheduleCLIService.handle(
                JSONRPCRequest(id: "l1", method: "schedule.list", params: ["host": .string("local")]),
                peer: operatorPeer,
                authorizer: authorizer,
                isRemoteHost: false,
                resolveHostID: { localHostID },
                perform: { cmd, scope in try await localService.handle(cmd, ownerScope: scope) }
            )
            #expect(localExplicitHost.error == nil, "\(localExplicitHost.error?.message ?? "")")

            let localBogusHost = await AgentScheduleCLIService.handle(
                JSONRPCRequest(id: "l2", method: "schedule.list", params: ["host": .string("unexpected-local")]),
                peer: operatorPeer,
                authorizer: authorizer,
                isRemoteHost: false,
                resolveHostID: { localHostID },
                perform: { cmd, scope in try await localService.handle(cmd, ownerScope: scope) }
            )
            #expect(localBogusHost.error?.code == "invalid_params")

            // 4. Preserved path: local call without "host" and remote workflow.list via CLIRemoteHostBridge.
            let localNoHost = await AgentScheduleCLIService.handle(
                JSONRPCRequest(id: "l3", method: "schedule.list", params: [:]),
                peer: operatorPeer,
                authorizer: authorizer,
                isRemoteHost: false,
                resolveHostID: { localHostID },
                perform: { cmd, scope in try await localService.handle(cmd, ownerScope: scope) }
            )
            #expect(localNoHost.error == nil)

            let remoteWorkflowList = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "w1", method: "workflow.list", params: ["host": .string("pair-h2")]),
                transport: transport,
                peer: operatorPeer,
                authorizer: authorizer
            )
            #expect(remoteWorkflowList.error == nil, "\(remoteWorkflowList.error?.message ?? "")")
            #expect(remoteWorkflowList.result?["host"]?.stringValue == "pair-h2")
        }

        // MARK: - F7-a: Target Host `.rooms` shares active WorkspaceRoomStore authority (local & remote Room Storage)

        @Test
        func f7aTargetHostScheduleRoomsMatchesSaveValidationWhenH2UsesH1RemoteRoomStorage() async throws {
            let h1HostID = UUID()
            let h2HostID = UUID()
            let r1Room = WorkspaceRoom(id: UUID(), name: "R1-Authoritative")
            let r2LocalOnlyRoom = WorkspaceRoom(id: UUID(), name: "R2-Local-Ignored")
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-f7a-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }

            let h2Dev = Self.makeInstance(hostID: h2HostID, pid: 4201, runtimeID: "rt-h2-dev", conversationID: "conv-h2-dev", directory: "/work/shared")
            let h2Rev = Self.makeInstance(hostID: h2HostID, pid: 4202, runtimeID: "rt-h2-rev", conversationID: "conv-h2-rev", directory: "/work/shared")
            let r1WithMembers = WorkspaceRoom(
                id: r1Room.id,
                name: r1Room.name,
                members: [
                    WorkspaceRoomMember(hostID: h2HostID, paneID: h2Dev.workspacePane.paneID),
                    WorkspaceRoomMember(hostID: h2HostID, paneID: h2Rev.workspacePane.paneID),
                ]
            )

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[HostIdentityClient.self].load = { h2HostID }
                $0[DeviceNameClient.self].current = { "Host H2" }
            } operation: {
                let h2Coordinator = AppCoordinator()
                // H2's local store has R2-Local-Ignored, while H2's Room Storage points to remote Primary Host H1 (R1-Authoritative).
                h2Coordinator.workspaceRoomStore.configureTransports(
                    localHost: WorkspaceRoomHostTransport { _ in
                        WorkspaceRoomsResponse(hostID: h2HostID, snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: [r2LocalOnlyRoom]))
                    },
                    remoteHostProvider: { pairID in
                        guard pairID == "pair-h1" else { return nil }
                        return WorkspaceRoomHostTransport { _ in
                            WorkspaceRoomsResponse(hostID: h1HostID, snapshot: WorkspaceRoomsSnapshot(revision: 2, rooms: [r1WithMembers]))
                        }
                    }
                )
                h2Coordinator.workspaceRoomStore.configureSource(
                    .primaryRemoteHost(pairID: "pair-h1", hostID: h1HostID, hostName: "Host H1")
                )

                let feature = AgentWorkflowScenario.feature
                let schedStore = AgentScheduleStore(fileURL: dir.appendingPathComponent("h2-schedules.json"), hostID: h2HostID)
                let h2ScheduleService = AgentScheduleService(
                    store: schedStore,
                    now: { now },
                    timeZone: { TimeZone(identifier: "Asia/Shanghai")! },
                    refreshInstances: { [h2Dev, h2Rev] },
                    inspectInstance: { $0 },
                    checkMessageAvailability: { _, _ in nil },
                    sendTrackedMessage: { _, _, _ in },
                    lookupMessage: { _ in nil },
                    lookupWorkflowArchive: { AgentWorkflowArchive(hostID: h2HostID, definitions: [], instances: [h2Dev, h2Rev], runs: []) },
                    resolveAvailableRooms: { try await h2Coordinator.resolveScheduleAvailableRooms() },
                    resolveRoomCatalog: { _ in [h2Dev, h2Rev] },
                    verifyRoomMembership: { targetRoomID, agentIDs, requiresFresh in
                        let members = agentIDs.map { WorkspaceRoomMember(hostID: $0.hostID, paneID: $0.paneID) }
                        try await h2Coordinator.verifyScheduleRoomMembership(
                            roomID: targetRoomID,
                            members: members,
                            requiresFreshAuthoritative: requiresFresh
                        )
                    },
                    resolveRoomName: { roomID in await MainActor.run { h2Coordinator.roomWorkflowDisplayName(roomID: roomID) } },
                    startWorkflow: { _ in throw AgentScheduleError("unused") }
                )

                // 1. Both H2 local and any remote Viewer querying H2 `.rooms` receive H1's R1-Authoritative (NOT R2-Local-Ignored)!
                let roomsResp = try await h2ScheduleService.handle(.init(.rooms, expectedHostID: h2HostID))
                #expect(roomsResp.rooms?.map(\.id) == [r1WithMembers.id])

                // 2. Preserved path: `.list` keeps `rooms == nil` (no extra payload on list/CLI/Orbie).
                let listResp = try await h2ScheduleService.handle(.init(.list, expectedHostID: h2HostID))
                #expect(listResp.rooms == nil)

                // 3. Creating a Workflow schedule on H2 with the room returned by `.rooms` (R1-Authoritative) SUCCEEDS,
                //    while H2's unconfigured local-only room (R2-Local-Ignored) is rejected with "This Room no longer exists.".
                let created = try await h2ScheduleService.handle(.init(.create(draft: AgentScheduleDraft(
                    name: "H2 via H1 Storage",
                    trigger: .daily(hour: 9, minute: 30),
                    action: .startWorkflow(
                        definitionID: feature.presetID,
                        roomID: r1WithMembers.id,
                        roleBindings: [feature.leadRoleID: h2Dev.target, feature.reviewerRoleID: h2Rev.target]
                    )
                )), expectedHostID: h2HostID))
                #expect(created.schedule != nil)

                await #expect(throws: Error.self) {
                    _ = try await h2ScheduleService.handle(.init(.create(draft: AgentScheduleDraft(
                        name: "H2 Local Stale Room",
                        trigger: .daily(hour: 9, minute: 30),
                        action: .startWorkflow(
                            definitionID: feature.presetID,
                            roomID: r2LocalOnlyRoom.id,
                            roleBindings: [feature.leadRoleID: h2Dev.target, feature.reviewerRoleID: h2Rev.target]
                        )
                    )), expectedHostID: h2HostID))
                }

                // 4. Switching H2 back to standalone local Room Storage returns R2-Local-Ignored cleanly.
                h2Coordinator.workspaceRoomStore.configureSource(.localHost(hostID: h2HostID))
                let localRoomsResp = try await h2ScheduleService.handle(.init(.rooms, expectedHostID: h2HostID))
                #expect(localRoomsResp.rooms?.map(\.id) == [r2LocalOnlyRoom.id])
            }
        }

        // MARK: - F9 (TC37 / TC39): AppCoordinator `onRunEnded` clears schedule activeRunID on manual End, approval reject & startup

        @Test
        func f9AppCoordinatorWorkflowRunEndedHookClearsScheduleActiveRunIDOnEndRejectAndStartup() async throws {
            let hostID = UUID()
            let roomID = UUID()
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-f9-coord-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }

            let wfDir = dir.appendingPathComponent("Workflows")
            let schedDir = dir.appendingPathComponent("Schedules")
            try FileManager.default.createDirectory(at: wfDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: schedDir, withIntermediateDirectories: true)

            let agent1 = Self.makeInstance(hostID: hostID, pid: 5101, runtimeID: "rt-5101", conversationID: "conv-5101", directory: "/work/f9")
            let agent2 = Self.makeInstance(hostID: hostID, pid: 5102, runtimeID: "rt-5102", conversationID: "conv-5102", directory: "/work/f9")
            let agent3 = Self.makeInstance(hostID: hostID, pid: 5103, runtimeID: "rt-5103", conversationID: "conv-5103", directory: "/work/f9")
            let agent4 = Self.makeInstance(hostID: hostID, pid: 5104, runtimeID: "rt-5104", conversationID: "conv-5104", directory: "/work/f9")

            let wfLedger = wfDir.appendingPathComponent("ledger.json")
            let seedStore = AgentWorkflowStore(fileURL: wfLedger, hostID: hostID)
            _ = try await seedStore.reconcile([
                AgentWorkflowObservation(agent1),
                AgentWorkflowObservation(agent2),
                AgentWorkflowObservation(agent3),
                AgentWorkflowObservation(agent4),
            ])

            func saveDef(name: String, agent: AgentWorkflowInstance) async throws -> (AgentWorkflowDefinition, UUID) {
                let node = AgentWorkflowNode(name: "Step", agentInstanceID: agent.id, initialTask: .textAndAttachments)
                var def = AgentWorkflowDefinition(
                    name: name,
                    hostID: hostID,
                    nodes: [node],
                    edges: [],
                    entryNodeID: node.id,
                    participants: [.init(agentInstanceID: agent.id, name: "Worker")],
                    workingDirectory: "/work/f9"
                )
                def.rememberTargets(from: [agent])
                let saved = try await seedStore.saveDefinition(def, expectedRevision: nil)
                return (saved, node.id)
            }

            let (def1, _) = try await saveDef(name: "F9-ManualEnd", agent: agent1)
            let prepNode2 = AgentWorkflowNode(name: "Proposal", content: .init(text: "Release notes"))
            let gateNode2 = AgentWorkflowNode(name: "Approve", approval: "Approve publish")
            var actionNode2 = AgentWorkflowNode(name: "Publish", agentInstanceID: agent2.id, input: .init(text: "Execute publish"))
            actionNode2.approvalID = gateNode2.id
            var rawDef2 = AgentWorkflowDefinition(
                name: "F9-Reject",
                hostID: hostID,
                nodes: [prepNode2, gateNode2, actionNode2],
                edges: [
                    AgentWorkflowEdge(source: prepNode2.id, target: gateNode2.id),
                    AgentWorkflowEdge(source: gateNode2.id, target: actionNode2.id),
                ],
                entryNodeID: prepNode2.id,
                initialInput: .init(text: "Publish"),
                participants: [.init(agentInstanceID: agent2.id, name: "Worker")],
                workingDirectory: "/work/f9"
            )
            rawDef2.rememberTargets(from: [agent2])
            let def2 = try await seedStore.saveDefinition(rawDef2, expectedRevision: nil)
            let (def3, _) = try await saveDef(name: "F9-Stale", agent: agent3)
            let (def4, _) = try await saveDef(name: "F9-Paused", agent: agent4)

            let runManualEnd = try await seedStore.start(
                definitionID: def1.id,
                expectedRevision: def1.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: roomID
            )
            let startedReject = try await seedStore.start(
                definitionID: def2.id,
                expectedRevision: def2.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: roomID
            )
            let runReject = try await seedStore.update(runID: startedReject.id) { execution in
                _ = try execution.prepareInvocation(nodeID: prepNode2.id, now: now)
                _ = try execution.prepareInvocation(nodeID: gateNode2.id, now: now)
            }
            let approvalInvID = try #require(runReject.pendingApproval?.id)
            let runStaleEnded = try await seedStore.start(
                definitionID: def3.id,
                expectedRevision: def3.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: roomID
            )
            _ = try await seedStore.update(runID: runStaleEnded.id, expectedRevision: runStaleEnded.revision) { $0.end() }

            let runStillPaused = try await seedStore.start(
                definitionID: def4.id,
                expectedRevision: def4.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: roomID
            )
            _ = try await seedStore.update(runID: runStillPaused.id, expectedRevision: runStillPaused.revision) {
                $0.pause(reason: "Paused for test", operatorInitiated: true)
            }

            // Seed Schedules/schedules.json pointing activeRunID at each of the 4 Runs.
            func makeSeededSchedule(name: String, def: AgentWorkflowDefinition, activeRunID: UUID) -> AgentSchedule {
                AgentSchedule(
                    hostID: hostID,
                    name: name,
                    trigger: .daily(hour: 23, minute: 55),
                    timeZoneID: "Asia/Shanghai",
                    action: .startWorkflow(AgentScheduleWorkflowAction(
                        definitionID: def.id,
                        definitionName: def.name,
                        expectedRevision: def.revision,
                        roomID: roomID
                    )),
                    nextRunAt: now.addingTimeInterval(86_400),
                    activeRunID: activeRunID,
                    createdAt: now,
                    updatedAt: now
                )
            }
            let schedManualEnd = makeSeededSchedule(name: "ManualEnd", def: def1, activeRunID: runManualEnd.id)
            let schedReject = makeSeededSchedule(name: "RejectApproval", def: def2, activeRunID: runReject.id)
            let schedStale = makeSeededSchedule(name: "StaleOnDisk", def: def3, activeRunID: runStaleEnded.id)
            let schedPaused = makeSeededSchedule(name: "StillPaused", def: def4, activeRunID: runStillPaused.id)
            let schedArchive = AgentScheduleArchive(
                hostID: hostID,
                schedules: [schedManualEnd, schedReject, schedStale, schedPaused]
            )
            let schedEncoder = JSONEncoder()
            schedEncoder.dateEncodingStrategy = .iso8601
            try schedEncoder.encode(schedArchive).write(
                to: schedDir.appendingPathComponent("schedules.json"),
                options: .atomic
            )

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[FeishuChannelClient.self] = FeishuChannelClient(
                    start: { AsyncThrowingStream { $0.finish() } },
                    send: { _ in },
                    stop: { }
                )
                $0[HostIdentityClient.self].load = { hostID }
                $0[DeviceNameClient.self].current = { "F9 Host" }
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: dir)
                await coordinator.setupAgentWorkflows()

                #expect(coordinator.agentWorkflowStartupError == nil)
                let workflowService = try #require(coordinator.agentWorkflowService)
                let scheduleService = try #require(coordinator.agentScheduleService)

                // 1. Startup reconciliation clears the already-ended Run while keeping active/paused Runs intact.
                await scheduleService.markHostStartupReady()
                #expect(try await scheduleService.store.schedule(id: schedStale.id)?.activeRunID == nil)
                #expect(try await scheduleService.store.schedule(id: schedManualEnd.id)?.activeRunID == runManualEnd.id)
                #expect(try await scheduleService.store.schedule(id: schedReject.id)?.activeRunID == runReject.id)
                #expect(try await scheduleService.store.schedule(id: schedPaused.id)?.activeRunID == runStillPaused.id)

                // 2. Manual End clears `activeRunID` directly via AppCoordinator's `onRunEnded` BEFORE returning!
                let liveManual = try #require(try await coordinator.agentWorkflowStore?.snapshot().runs.first(where: { $0.id == runManualEnd.id }))
                let ended = try await workflowService.end(runID: liveManual.id, expectedRevision: liveManual.revision)
                #expect(ended.status == .ended)
                #expect(try await scheduleService.store.schedule(id: schedManualEnd.id)?.activeRunID == nil)

                // 3. Approval rejection ending a Run clears `activeRunID` directly via `onRunEnded` BEFORE returning!
                let liveReject = try #require(try await coordinator.agentWorkflowStore?.snapshot().runs.first(where: { $0.id == runReject.id }))
                let rejected = try await workflowService.decideApproval(
                    runID: liveReject.id,
                    invocationID: approvalInvID,
                    expectedRevision: liveReject.revision,
                    approve: false
                )
                #expect(rejected.status == .ended)
                #expect(try await scheduleService.store.schedule(id: schedReject.id)?.activeRunID == nil)

                // 4. Preserved path: non-terminal paused Run keeps its `activeRunID` untouched.
                #expect(try await scheduleService.store.schedule(id: schedPaused.id)?.activeRunID == runStillPaused.id)
                await coordinator.stopAgentWorkflows()
            }
        }
    }
#endif

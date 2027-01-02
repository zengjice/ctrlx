import ConcurrencyExtras
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentScheduleServiceTests {
    private final class MutableClock: @unchecked Sendable {
        var now: Date
        var timeZone: TimeZone

        init(now: Date, timeZone: TimeZone = TimeZone(identifier: "Asia/Shanghai")!) {
            self.now = now
            self.timeZone = timeZone
        }
    }

    private final class HarnessState: @unchecked Sendable {
        var instances: [AgentWorkflowInstance] = []
        var inspectedOverride: (@Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance)?
        var messageAvailability: String?
        var hasLocalDraft = false
        var sentMessages: [(UUID, AgentWorkflowInstance, String)] = []
        var messageLedger: [UUID: AgentMessage] = [:]
        var onSendMessage: (@Sendable (UUID, AgentWorkflowInstance, String) async throws -> Void)?
        var workflowArchive: AgentWorkflowArchive
        var startedWorkflows: [AgentScheduleWorkflowStartRequest] = []
        var onStartWorkflow: (@Sendable (AgentScheduleWorkflowStartRequest) async throws -> AgentWorkflowRun)?
        var notifications: [AgentScheduleNotificationEvent] = []
        var failPersist = false
        var orbieDir: String?

        init(hostID: UUID) {
            self.workflowArchive = AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [], runs: [])
        }
    }

    private static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0, tzID: String = "Asia/Shanghai") -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: tzID)!
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    private static func makeInstance(
        hostID: UUID,
        agentPaneUUID: UUID = UUID(),
        pluginID: String = "codex",
        pid: Int32 = 1001,
        runtimeID: String = "rt-1",
        conversationID: String = "conv-a1",
        workingDirectory: String = "/tmp/project",
        displayName: String = "Agent A1",
        readiness: AgentWorkflowReadiness = .ready,
        maxInputBytes: Int = 256 * 1_024
    ) -> AgentWorkflowInstance {
        AgentWorkflowInstance(
            hostID: hostID,
            pluginID: pluginID,
            processID: pid,
            processRuntimeID: runtimeID,
            workspacePane: WorkspacePaneIdentity(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: agentPaneUUID),
            paneID: "%1",
            conversationID: conversationID,
            displayName: displayName,
            workingDirectory: workingDirectory,
            capabilities: AgentWorkflowCapabilities(maximumInputBytes: maxInputBytes),
            readiness: readiness
        )
    }

    private static func makeHarness(
        hostID: UUID = UUID(),
        fileURL: URL? = nil,
        clock: MutableClock? = nil,
        deferUntilHostReady: Bool = false,
        acceptanceTimeoutSeconds: TimeInterval = 35
    ) -> (AgentScheduleStore, AgentScheduleService, HarnessState, MutableClock, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-\(UUID().uuidString)")
        let url = fileURL ?? dir.appendingPathComponent("Schedules/schedules.json")
        let clk = clock ?? MutableClock(now: date(2027, 1, 4, 9, 0, 0))
        let state = HarnessState(hostID: hostID)

        let store = AgentScheduleStore(
            fileURL: url,
            hostID: hostID,
            persistData: { data, dest in
                if state.failPersist {
                    throw AgentScheduleError("Injected disk write failure", code: "io_error")
                }
                let parent = dest.deletingLastPathComponent()
                if !FileManager.default.fileExists(atPath: parent.path) {
                    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                }
                try data.write(to: dest, options: .atomic)
            }
        )

        let service = AgentScheduleService(
            store: store,
            now: { clk.now },
            timeZone: { clk.timeZone },
            pollInterval: .seconds(15),
            acceptanceTimeoutSeconds: acceptanceTimeoutSeconds,
            deferUntilHostReady: deferUntilHostReady,
            refreshInstances: { state.instances },
            inspectInstance: { inst in
                if let custom = state.inspectedOverride {
                    return try await custom(inst)
                }
                return state.instances.first(where: { $0.agentID == inst.agentID }) ?? inst
            },
            checkMessageAvailability: { _, _ in state.messageAvailability },
            hasLocalChatDraft: { _ in state.hasLocalDraft },
            sendTrackedMessage: { fireID, instance, text in
                state.sentMessages.append((fireID, instance, text))
                if let custom = state.onSendMessage {
                    try await custom(fireID, instance, text)
                } else {
                    var msg = AgentMessage(id: fireID, instance: instance, text: text, now: clk.now)
                    msg.status = .awaitingAcceptance
                    state.messageLedger[fireID] = msg
                }
            },
            lookupMessage: { id in state.messageLedger[id] },
            lookupWorkflowArchive: { state.workflowArchive },
            resolveRoomCatalog: { _ in state.instances },
            resolveRoomName: { _ in "Room R1" },
            startWorkflow: { req in
                state.startedWorkflows.append(req)
                if let custom = state.onStartWorkflow {
                    return try await custom(req)
                }
                let def: AgentWorkflowDefinition
                if let custom = state.workflowArchive.definitions.first(where: { $0.id == req.definitionID }) {
                    def = custom
                } else {
                    def = try AgentWorkflowScenario.builtIn(id: req.definitionID)!.builtInDefinition(hostID: hostID, options: req.presetOptions)
                }
                let run = AgentWorkflowRun(
                    id: req.requestID,
                    definition: def,
                    instances: Array(req.expectedInstances.values),
                    createdAt: clk.now,
                    authorizationExpiresAt: req.authorizationExpiresAt,
                    roomID: req.startRoomID
                )
                state.workflowArchive.runs.append(run)
                return run
            },
            orbieDirectoryPath: { state.orbieDir },
            deliverNotification: { event in
                state.notifications.append(event)
            }
        )
        return (store, service, state, clk, url)
    }

    private static func makeCustomDefinition(
        hostID: UUID,
        revision: Int = 1,
        boundAgent: AgentWorkflowInstance? = nil,
        autoCreateDir: String? = nil,
        attachmentIDs: [UUID] = []
    ) -> AgentWorkflowDefinition {
        let roleID = UUID()
        let nodeID = UUID()
        let node = AgentWorkflowNode(
            id: nodeID,
            name: "Work",
            agentInstanceID: roleID,
            input: AgentWorkflowInput(text: "Do work", attachmentIDs: attachmentIDs)
        )
        var def = AgentWorkflowDefinition(
            id: UUID(),
            revision: revision,
            name: "Custom WF",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: nodeID,
            participants: [AgentWorkflowParticipant(agentInstanceID: roleID, name: "Worker")],
            workingDirectory: autoCreateDir ?? boundAgent?.workingDirectory
        )
        def.agentTargets = boundAgent.map { [roleID: $0.target] }
        def.agentLaunchSpecs = autoCreateDir.map {
            [roleID: AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .existingRoom, workingDirectory: $0, roomName: "Room R1")]
        }
        return def
    }

    // MARK: - TC7: Atomic store, 0700 perms, revision conflict, fail-closed corrupt/hostID/schema, change stream

    @Test
    func tc7StorePersistencePermissionsRevisionConflictAndFailClosed() async throws {
        let hostID = UUID()
        let (store, service, state, clk, url) = Self.makeHarness(hostID: hostID)
        let agent = Self.makeInstance(hostID: hostID)
        state.instances = [agent]

        let changeStream = await store.changes()
        let observerTask = Task<Int, Never> {
            var count = 0
            for await _ in changeStream {
                count += 1
                if count >= 2 { break }
            }
            return count
        }

        let created = try await service.createSchedule(.init(
            name: "Morning Ping",
            trigger: .once(at: clk.now.addingTimeInterval(300)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "TC7 ping")
        ))
        #expect(created.revision == 1)

        // Verify directory permissions 0700.
        let attrs = try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)
        let posix = attrs[.posixPermissions] as? Int
        #expect(posix == 0o700)

        // Two clients racing on same revision 1: first succeeds (r2), second fails with revision_conflict.
        let updated = try await service.updateSchedule(
            id: created.id,
            expectedRevision: 1,
            draft: .init(
                name: "Morning Ping v2",
                trigger: .once(at: clk.now.addingTimeInterval(600)),
                action: .sendAgentMessage(agentID: agent.agentID, text: "TC7 v2")
            )
        )
        #expect(updated.revision == 2)
        let changeCount = await observerTask.value
        #expect(changeCount >= 2)

        await #expect(throws: AgentScheduleError.self) {
            _ = try await service.updateSchedule(
                id: created.id,
                expectedRevision: 1,
                draft: .init(
                    name: "Stale Client",
                    trigger: .once(at: clk.now.addingTimeInterval(600)),
                    action: .sendAgentMessage(agentID: agent.agentID, text: "stale")
                )
            )
        }

        // Wrong hostID fails closed without overwriting disk.
        let otherHostStore = AgentScheduleStore(fileURL: url, hostID: UUID())
        await #expect(throws: AgentScheduleError.self) {
            _ = try await otherHostStore.snapshot()
        }
        #expect(try await store.reloadFromDisk().schedules.count == 1)

        // Corrupt JSON fails closed and preserves file bytes.
        let corruptURL = url.deletingLastPathComponent().appendingPathComponent("corrupt.json")
        let corruptBytes = Data("{not valid json".utf8)
        try corruptBytes.write(to: corruptURL)
        let corruptStore = AgentScheduleStore(fileURL: corruptURL, hostID: hostID)
        await #expect(throws: AgentScheduleError.self) {
            _ = try await corruptStore.snapshot()
        }
        #expect(try Data(contentsOf: corruptURL) == corruptBytes)

        // Unknown schema version fails closed without overwriting.
        let badSchemaURL = url.deletingLastPathComponent().appendingPathComponent("bad-schema.json")
        let badSchemaData = Data(#"{"schemaVersion":99,"hostID":"\#(hostID.uuidString)","schedules":[]}"#.utf8)
        try badSchemaData.write(to: badSchemaURL)
        let badSchemaStore = AgentScheduleStore(fileURL: badSchemaURL, hostID: hostID)
        await #expect(throws: AgentScheduleError.self) {
            _ = try await badSchemaStore.snapshot()
        }
        #expect(try Data(contentsOf: badSchemaURL) == badSchemaData)
    }

    // MARK: - TC8 & TC9: Startup gate, wake, shutdown, recurring max-1 catch-up, 24h one-shot boundary

    @Test
    func tc8AndTc9StartupGateWakeShutdownAndMissedFireBoundaries() async throws {
        let hostID = UUID()
        let clk = MutableClock(now: Self.date(2027, 1, 4, 9, 0, 0))
        let (_, service, state, _, _) = Self.makeHarness(hostID: hostID, clock: clk, deferUntilHostReady: true)
        let agent = Self.makeInstance(hostID: hostID)
        state.instances = [agent]

        // Create 3 one-shot schedules + 1 recurring 15m schedule.
        let sUnder24h = try await service.createSchedule(.init(
            name: "Under 24h",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "under")
        ))
        let sExact24h = try await service.createSchedule(.init(
            name: "Exact 24h",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "exact")
        ))
        let sOver24h = try await service.createSchedule(.init(
            name: "Over 24h",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "over")
        ))
        let sRecurring = try await service.createSchedule(.init(
            name: "Every 15m",
            trigger: .interval(minutes: 15, anchor: clk.now),
            action: .sendAgentMessage(agentID: agent.agentID, text: "tick")
        ))

        // Advance past due before Host ready -> ZERO execution (TC8)!
        clk.now = Self.date(2027, 1, 4, 10, 7, 0)
        await service.evaluateDueSchedules()
        #expect(state.sentMessages.isEmpty)

        // Test 24:00:01 boundary on a fresh schedule set:
        // First mark ready at 10:07 -> recurring catches up AT MOST ONCE and nextRunAt becomes 10:15!
        state.onSendMessage = { fireID, inst, text in
            var msg = AgentMessage(id: fireID, instance: inst, text: text, now: clk.now)
            msg.status = .running
            msg.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "turn-\(fireID)", transcriptPath: "/tmp/t.jsonl", text: "")
            state.messageLedger[fireID] = msg
        }
        await service.markHostStartupReady()
        let recAfter = try #require(try await service.showSchedule(id: sRecurring.id))
        #expect(recAfter.recentRuns.count == 1)
        #expect(recAfter.nextRunAt == Self.date(2027, 1, 4, 10, 15, 0))
        _ = (sUnder24h, sExact24h, sOver24h)

        // Now test exact one-shot boundaries: 23:59:59, 24:00:00, 24:00:01.
        let dueBase = Self.date(2027, 1, 5, 9, 0, 0)
        clk.now = dueBase.addingTimeInterval(-60)
        let b1 = try await service.createSchedule(.init(name: "23:59:59", trigger: .once(at: dueBase), action: .sendAgentMessage(agentID: agent.agentID, text: "b1")))
        let b2 = try await service.createSchedule(.init(name: "24:00:00", trigger: .once(at: dueBase), action: .sendAgentMessage(agentID: agent.agentID, text: "b2")))
        let b3 = try await service.createSchedule(.init(name: "24:00:01", trigger: .once(at: dueBase), action: .sendAgentMessage(agentID: agent.agentID, text: "b3")))

        // Advance to 23:59:59 late -> b1 fires; let's check individually via dedicated clocks for exactness.
        let (_, svcB1, stB1, clkB1, _) = Self.makeHarness(hostID: hostID, clock: MutableClock(now: dueBase.addingTimeInterval(-60)))
        stB1.instances = [agent]
        stB1.onSendMessage = { id, inst, txt in
            var m = AgentMessage(id: id, instance: inst, text: txt, now: clkB1.now)
            m.status = .running
            m.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "t1", transcriptPath: "/tmp/t", text: "")
            stB1.messageLedger[id] = m
        }
        let one1 = try await svcB1.createSchedule(.init(name: "b1", trigger: .once(at: dueBase), action: .sendAgentMessage(agentID: agent.agentID, text: "b1")))
        clkB1.now = dueBase.addingTimeInterval(86_399)
        await svcB1.evaluateDueSchedules()
        #expect(try await svcB1.showSchedule(id: one1.id)?.lastRun?.outcome == .succeeded)

        let (_, svcB2, stB2, clkB2, _) = Self.makeHarness(hostID: hostID, clock: MutableClock(now: dueBase.addingTimeInterval(-60)))
        stB2.instances = [agent]
        stB2.onSendMessage = { id, inst, txt in
            var m = AgentMessage(id: id, instance: inst, text: txt, now: clkB2.now)
            m.status = .running
            m.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "t2", transcriptPath: "/tmp/t", text: "")
            stB2.messageLedger[id] = m
        }
        let one2 = try await svcB2.createSchedule(.init(name: "b2", trigger: .once(at: dueBase), action: .sendAgentMessage(agentID: agent.agentID, text: "b2")))
        clkB2.now = dueBase.addingTimeInterval(86_400)
        await svcB2.evaluateDueSchedules()
        #expect(try await svcB2.showSchedule(id: one2.id)?.lastRun?.outcome == .succeeded)

        let (_, svcB3, stB3, clkB3, _) = Self.makeHarness(hostID: hostID, clock: MutableClock(now: dueBase.addingTimeInterval(-60)))
        stB3.instances = [agent]
        let one3 = try await svcB3.createSchedule(.init(name: "b3", trigger: .once(at: dueBase), action: .sendAgentMessage(agentID: agent.agentID, text: "b3")))
        clkB3.now = dueBase.addingTimeInterval(86_401)
        await svcB3.evaluateDueSchedules()
        let missed = try #require(try await svcB3.showSchedule(id: one3.id))
        #expect(missed.lastRun?.outcome == .missed)
        #expect(missed.enabled == false)
        #expect(stB3.sentMessages.isEmpty)

        // Shutdown stops further scheduling.
        await svcB1.shutdown()
        let sentBefore = stB1.sentMessages.count
        clkB1.now = clkB1.now.addingTimeInterval(3600)
        await svcB1.evaluateDueSchedules()
        #expect(stB1.sentMessages.count == sentBefore)
        _ = (b1, b2, b3)
    }

    // MARK: - TC10: Persist failure before claim (zero dispatch) and settlement write failure (idempotent recovery)

    @Test
    func tc10WriteFailureBeforeClaimZeroDispatchAndSettlementFailureRecoversWithoutDuplicate() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID)
        let agent = Self.makeInstance(hostID: hostID)
        state.instances = [agent]

        let sched = try await service.createSchedule(.init(
            name: "Disk Fault Test",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "TC10")
        ))

        // Fail disk BEFORE claim -> zero dispatch!
        clk.now = clk.now.addingTimeInterval(60)
        state.failPersist = true
        await service.evaluateDueSchedules()
        #expect(state.sentMessages.isEmpty)

        // Restore disk for claim, then fail disk right during settlement!
        state.failPersist = false
        state.onSendMessage = { fireID, inst, text in
            var msg = AgentMessage(id: fireID, instance: inst, text: text, now: clk.now)
            msg.status = .running
            msg.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "turn-10", transcriptPath: "/tmp/t.jsonl", text: "")
            state.messageLedger[fireID] = msg
            // Fail the settlement write!
            state.failPersist = true
        }
        await service.evaluateDueSchedules()
        #expect(state.sentMessages.count == 1)
        // inFlightFire remained persisted because settlement write failed.
        #expect(try await service.showSchedule(id: sched.id)?.inFlightFire?.phase == .dispatched)

        // Restore disk & re-evaluate -> reconciles cleanly to .succeeded WITHOUT sending a second time!
        state.failPersist = false
        await service.evaluateDueSchedules()
        #expect(state.sentMessages.count == 1)
        let settled = try #require(try await service.showSchedule(id: sched.id))
        #expect(settled.inFlightFire == nil)
        #expect(settled.lastRun?.outcome == .succeeded)
    }

    // MARK: - TC11: Concurrent poll/wake/runNow at most once; standalone runNow preserves nextRunAt & one-shot; disabled rejected

    @Test
    func tc11RunNowManualSemanticsDisabledRejectionAndConcurrency() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID)
        let agent = Self.makeInstance(hostID: hostID)
        state.instances = [agent]
        state.onSendMessage = { fireID, inst, text in
            var msg = AgentMessage(id: fireID, instance: inst, text: text, now: clk.now)
            msg.status = .running
            msg.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "turn-\(fireID)", transcriptPath: "/tmp/t.jsonl", text: "")
            state.messageLedger[fireID] = msg
        }

        let future = clk.now.addingTimeInterval(600)
        let once = try await service.createSchedule(.init(
            name: "OneShot Manual",
            trigger: .once(at: future),
            action: .sendAgentMessage(agentID: agent.agentID, text: "manual-once")
        ))

        // Standalone runNow does NOT alter nextRunAt or disable one-shot!
        let (afterManual, record) = try await service.runNow(id: once.id, expectedRevision: once.revision)
        #expect(record?.triggerKind == .manual)
        #expect(record?.outcome == .succeeded)
        #expect(afterManual.enabled == true)
        #expect(afterManual.nextRunAt == future)

        // Disabled schedule rejects runNow.
        let disabled = try await service.setEnabled(id: once.id, expectedRevision: afterManual.revision, enabled: false)
        await #expect(throws: AgentScheduleError.self) {
            _ = try await service.runNow(id: disabled.id, expectedRevision: disabled.revision)
        }

        // Concurrent poll + wake + runNow at due time -> at most 1 dispatch!
        let reenabled = try await service.setEnabled(id: disabled.id, expectedRevision: disabled.revision, enabled: true)
        state.sentMessages.removeAll()
        clk.now = future
        state.onSendMessage = { fireID, inst, text in
            try? await Task.sleep(for: .milliseconds(40))
            var msg = AgentMessage(id: fireID, instance: inst, text: text, now: clk.now)
            msg.status = .running
            msg.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "turn-\(fireID)", transcriptPath: "/tmp/t.jsonl", text: "")
            state.messageLedger[fireID] = msg
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await service.evaluateDueSchedules() }
            group.addTask { await service.evaluateDueSchedules() }
            group.addTask { _ = try? await service.runNow(id: reenabled.id, expectedRevision: reenabled.revision) }
        }
        #expect(state.sentMessages.count == 1)
    }

    // MARK: - TC12: Crash/restart reconciliation across all phases

    @Test
    func tc12RestartReconciliationNeverBlindlyReplays() async throws {
        let hostID = UUID()
        let (store1, service1, state1, clk, url) = Self.makeHarness(hostID: hostID)
        let agent = Self.makeInstance(hostID: hostID)
        state1.instances = [agent]

        // 1. Dispatched message awaiting acceptance when Host restarts -> .uncertain, zero resend!
        let s1 = try await service1.createSchedule(.init(
            name: "Unconfirmed Send",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "TC12-a")
        ))
        clk.now = clk.now.addingTimeInterval(60)
        await service1.evaluateDueSchedules()
        #expect(state1.sentMessages.count == 1)
        #expect(try await store1.schedule(id: s1.id)?.inFlightFire?.phase == .dispatched)

        // Simulate Host restart #1 using same disk file.
        let (_, service2, state2, _, _) = Self.makeHarness(hostID: hostID, fileURL: url, clock: clk)
        state2.instances = [agent]
        state2.messageLedger = state1.messageLedger
        await service2.evaluateDueSchedules()
        #expect(state2.sentMessages.isEmpty)
        let afterRestart1 = try #require(try await service2.showSchedule(id: s1.id))
        #expect(afterRestart1.lastRun?.outcome == .uncertain)
        #expect(afterRestart1.inFlightFire == nil)

        // Consecutive Host restart #2 still does nothing.
        let (_, service3, state3, _, _) = Self.makeHarness(hostID: hostID, fileURL: url, clock: clk)
        state3.instances = [agent]
        await service3.evaluateDueSchedules()
        #expect(state3.sentMessages.isEmpty)
    }

    // MARK: - TC13 & TC14: Verified native acceptance only; post-acceptance turn failure stays succeeded; unverified/wrong session -> never succeeded

    @Test
    func tc13AndTc14VerifiedAcceptanceSemantics() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID, acceptanceTimeoutSeconds: 35)
        let agent = Self.makeInstance(hostID: hostID)
        state.instances = [agent]

        let sched = try await service.createSchedule(.init(
            name: "Verified Msg",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "TC13-msg")
        ))
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()

        // Right after send, status is .awaitingAcceptance -> schedule MUST NOT be marked .succeeded yet!
        let mid = try #require(try await service.showSchedule(id: sched.id))
        #expect(mid.inFlightFire?.phase == .dispatched)
        #expect(mid.lastRun == nil)
        let fireID = try #require(mid.inFlightFire?.fireID)

        // Wrong-session receipt does NOT verify acceptance!
        var wrongSessionMsg = state.messageLedger[fireID]!
        wrongSessionMsg.instance.conversationID = "conv-wrong"
        wrongSessionMsg.status = .running
        wrongSessionMsg.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "wrong", transcriptPath: "/tmp/w", text: "")
        state.messageLedger[fireID] = wrongSessionMsg
        await service.handleMessageUpdated(messageID: fireID)
        #expect(try await service.showSchedule(id: sched.id)?.lastRun == nil)

        // Authentic verified acceptance receipt settles .succeeded!
        var acceptedMsg = AgentMessage(id: fireID, instance: agent, text: "TC13-msg", now: clk.now)
        acceptedMsg.status = .running
        acceptedMsg.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "turn-ok", transcriptPath: "/tmp/ok.jsonl", text: "")
        state.messageLedger[fireID] = acceptedMsg
        await service.handleMessageUpdated(messageID: fireID)
        let settled = try #require(try await service.showSchedule(id: sched.id))
        #expect(settled.lastRun?.outcome == .succeeded)
        #expect(settled.lastRun?.messageID == fireID)

        // Later Agent turn fails -> schedule success is NOT altered!
        acceptedMsg.status = .failed
        acceptedMsg.completedAt = clk.now.addingTimeInterval(10)
        state.messageLedger[fireID] = acceptedMsg
        await service.evaluateDueSchedules()
        #expect(try await service.showSchedule(id: sched.id)?.lastRun?.outcome == .succeeded)

        // TC14: Acceptance timeout -> .uncertain with zero resend!
        let timeoutSched = try await service.createSchedule(.init(
            name: "Timeout Msg",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "TC14-timeout")
        ))
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        let sendCountBeforeTimeout = state.sentMessages.count
        clk.now = clk.now.addingTimeInterval(36)
        await service.evaluateDueSchedules()
        #expect(state.sentMessages.count == sendCountBeforeTimeout)
        #expect(try await service.showSchedule(id: timeoutSched.id)?.lastRun?.outcome == .uncertain)
    }

    // MARK: - TC16 & TC17: Busy/draft/offline skip vs deferRetry window, restart, backlog prevention, disable cancel

    @Test
    func tc16AndTc17BusySkipAndDeferRetryLifecycle() async throws {
        let hostID = UUID()
        let (_, service, state, clk, url) = Self.makeHarness(hostID: hostID)
        let agent = Self.makeInstance(hostID: hostID)
        state.instances = [agent]

        // TC16: Local chat draft blocks delivery under default .skip with zero write + notification.
        let skipSched = try await service.createSchedule(.init(
            name: "Skip On Draft",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "TC16"),
            busyPolicy: .skip
        ))
        state.hasLocalDraft = true
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        #expect(state.sentMessages.isEmpty)
        let skipped = try #require(try await service.showSchedule(id: skipSched.id))
        #expect(skipped.lastRun?.outcome == .skipped)
        #expect(state.notifications.contains(where: { $0.scheduleID == skipSched.id && $0.outcome == .skipped }))

        // TC17: deferRetry(5m) recovers at 4:59 -> delivers once!
        state.hasLocalDraft = false
        var busyAgent = agent
        busyAgent.readiness = .busy
        state.instances = [busyAgent]

        let deferSched = try await service.createSchedule(.init(
            name: "Defer 5m",
            trigger: .interval(minutes: 2, anchor: clk.now),
            action: .sendAgentMessage(agentID: agent.agentID, text: "TC17"),
            busyPolicy: .deferRetry(maxDelayMinutes: 5)
        ))
        clk.now = clk.now.addingTimeInterval(120) // first due at +2m
        await service.evaluateDueSchedules()
        let deferred = try #require(try await service.showSchedule(id: deferSched.id))
        #expect(deferred.inFlightFire?.phase == .deferredWaiting)
        let originalDeadline = try #require(deferred.inFlightFire?.deferDeadline)

        // Restart during defer -> original deadline preserved!
        let (_, restartedService, restartedState, _, _) = Self.makeHarness(hostID: hostID, fileURL: url, clock: clk)
        restartedState.instances = [busyAgent]
        clk.now = clk.now.addingTimeInterval(240) // +4m (crossed another 2m cycle -> NO backlog!)
        await restartedService.evaluateDueSchedules()
        let stillDeferred = try #require(try await restartedService.showSchedule(id: deferSched.id))
        #expect(stillDeferred.inFlightFire?.deferDeadline == originalDeadline)

        // Become ready at 4:59 -> delivers ONCE!
        restartedState.instances = [agent]
        restartedState.onSendMessage = { id, inst, txt in
            var m = AgentMessage(id: id, instance: inst, text: txt, now: clk.now)
            m.status = .running
            m.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "t17", transcriptPath: "/tmp/t", text: "")
            restartedState.messageLedger[id] = m
        }
        clk.now = originalDeadline.addingTimeInterval(-1) // 4:59
        await restartedService.evaluateDueSchedules()
        #expect(restartedState.sentMessages.count == 1)
        #expect(try await restartedService.showSchedule(id: deferSched.id)?.lastRun?.outcome == .succeeded)

        // Defer expiry at 5:00 exact -> skipped; and disable cancels pending defer.
        restartedState.instances = [busyAgent]
        let expireSched = try await restartedService.createSchedule(.init(
            name: "Defer Expire",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "TC17-exp"),
            busyPolicy: .deferRetry(maxDelayMinutes: 5)
        ))
        clk.now = clk.now.addingTimeInterval(60)
        await restartedService.evaluateDueSchedules()
        clk.now = clk.now.addingTimeInterval(300) // exact 5:00
        await restartedService.evaluateDueSchedules()
        #expect(try await restartedService.showSchedule(id: expireSched.id)?.lastRun?.outcome == .skipped)

        let cancelDefer = try await restartedService.createSchedule(.init(
            name: "Defer Cancel",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "TC17-cancel"),
            busyPolicy: .deferRetry(maxDelayMinutes: 5)
        ))
        clk.now = clk.now.addingTimeInterval(60)
        await restartedService.evaluateDueSchedules()
        let pending = try #require(try await restartedService.showSchedule(id: cancelDefer.id))
        #expect(pending.inFlightFire?.phase == .deferredWaiting)
        let disabled = try await restartedService.setEnabled(id: pending.id, expectedRevision: pending.revision, enabled: false)
        #expect(disabled.inFlightFire == nil)
    }

    // MARK: - TC18: Message target drift pauses; same-conv + same-dir restart continues

    @Test
    func tc18AgentDriftPausesWhileSameConversationRestartContinues() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID)
        let paneUUID = UUID()
        let original = Self.makeInstance(hostID: hostID, agentPaneUUID: paneUUID, pid: 1001, runtimeID: "rt-1", conversationID: "conv-1", workingDirectory: "/work/a")
        state.instances = [original]
        state.onSendMessage = { id, inst, txt in
            var m = AgentMessage(id: id, instance: inst, text: txt, now: clk.now)
            m.status = .running
            m.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "t-\(id)", transcriptPath: "/tmp/t", text: "")
            state.messageLedger[id] = m
        }

        let sched = try await service.createSchedule(.init(
            name: "Pinned Agent",
            trigger: .interval(minutes: 5, anchor: clk.now),
            action: .sendAgentMessage(agentID: original.agentID, text: "TC18")
        ))

        // Same conversation + same working directory after restart (new PID/runtimeID) -> CONTINUES!
        let restartedSame = Self.makeInstance(hostID: hostID, agentPaneUUID: paneUUID, pid: 2002, runtimeID: "rt-2", conversationID: "conv-1", workingDirectory: "/work/a")
        state.instances = [restartedSame]
        clk.now = clk.now.addingTimeInterval(300)
        await service.evaluateDueSchedules()
        #expect(state.sentMessages.count == 1)
        #expect(state.sentMessages.first?.1.processID == 2002)

        // Conversation switched -> PAUSES with needsReconfirmation, ZERO delivery!
        let drifted = Self.makeInstance(hostID: hostID, agentPaneUUID: paneUUID, pid: 3003, runtimeID: "rt-3", conversationID: "conv-2", workingDirectory: "/work/a")
        state.instances = [drifted]
        clk.now = clk.now.addingTimeInterval(300)
        await service.evaluateDueSchedules()
        #expect(state.sentMessages.count == 1)
        let paused = try #require(try await service.showSchedule(id: sched.id))
        #expect(paused.enabled == false)
        #expect(paused.needsReconfirmation == true)

        // Plain enable without reconfirm fails; enable with reconfirm updates pinned snapshot!
        await #expect(throws: AgentScheduleError.self) {
            _ = try await service.setEnabled(id: paused.id, expectedRevision: paused.revision, enabled: true, reconfirm: false)
        }
        let reconfirmed = try await service.setEnabled(id: paused.id, expectedRevision: paused.revision, enabled: true, reconfirm: true)
        #expect(reconfirmed.enabled == true)
        #expect(reconfirmed.needsReconfirmation == false)
        if case let .sendAgentMessage(action) = reconfirmed.action {
            #expect(action.expectedConversationID == "conv-2")
        } else {
            Issue.record("Expected message action")
        }
    }

    // MARK: - TC19, TC20, TC22, TC23, TC44: Workflow preset, overlap beyond 20 runs, revision drift, W4 attachment rejection

    @Test
    func tc19Tc20Tc22Tc23Tc44WorkflowScheduleOverlapDriftAndAttachmentRejection() async throws {
        let hostID = UUID()
        let (_, service, state, clk, url) = Self.makeHarness(hostID: hostID)
        let boundAgent = Self.makeInstance(hostID: hostID)
        state.instances = [boundAgent]
        let roomID = UUID()

        // TC44 (W4): Workflow with attachment references rejected on create!
        let w4 = Self.makeCustomDefinition(hostID: hostID, boundAgent: boundAgent, attachmentIDs: [UUID()])
        state.workflowArchive.definitions.append(w4)
        await #expect(throws: AgentScheduleError.self) {
            _ = try await service.createSchedule(.init(
                name: "W4 Reject",
                trigger: .once(at: clk.now.addingTimeInterval(60)),
                action: .startWorkflow(definitionID: w4.id, roomID: roomID)
            ))
        }

        // TC19 + TC20 + TC23: All auto-create workflow W3 with activeRunID overlap beyond 20 history items + restart!
        let w3 = Self.makeCustomDefinition(hostID: hostID, revision: 1, autoCreateDir: "/work/proj")
        state.workflowArchive.definitions.append(w3)
        let wfSched = try await service.createSchedule(.init(
            name: "W3 Periodic",
            trigger: .interval(minutes: 1, anchor: clk.now),
            action: .startWorkflow(
                definitionID: w3.id,
                roomID: roomID,
                initialInputText: "Run W3",
                authorizationDurationSeconds: 1800
            ),
            busyPolicy: .skip,
            notifyOnCompletion: true
        ))

        // First fire creates Run #1 with requestID == fireID and auth expiry = fireTime + 1800s!
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        #expect(state.startedWorkflows.count == 1)
        #expect(state.startedWorkflows[0].authorizationExpiresAt == clk.now.addingTimeInterval(1800))
        let afterFirst = try #require(try await service.showSchedule(id: wfSched.id))
        let run1ID = try #require(afterFirst.activeRunID)
        #expect(afterFirst.lastRun?.outcome == .succeeded)
        #expect(afterFirst.lastRun?.workflowRunID == run1ID)

        // Fire 25 more times while Run #1 stays non-terminal across .running, .paused, .finishing -> ZERO second Runs,
        // even after recentRuns truncates to 20 items!
        for i in 0..<25 {
            if i == 8 { state.workflowArchive.runs[0].status = .paused }
            if i == 16 { state.workflowArchive.runs[0].status = .finishing }
            clk.now = clk.now.addingTimeInterval(60)
            await service.evaluateDueSchedules()
        }
        #expect(state.startedWorkflows.count == 1)
        let after25 = try #require(try await service.showSchedule(id: wfSched.id))
        #expect(after25.recentRuns.count == AgentScheduleWire.maximumHistoryCount)
        #expect(after25.activeRunID == run1ID)

        // Restart Host while Run #1 still non-terminal -> overlap STILL blocked!
        let (_, svc2, st2, _, _) = Self.makeHarness(hostID: hostID, fileURL: url, clock: clk)
        st2.workflowArchive = state.workflowArchive
        clk.now = clk.now.addingTimeInterval(60)
        await svc2.evaluateDueSchedules()
        #expect(st2.startedWorkflows.isEmpty)

        // End Run #1 -> next trigger creates Run #2!
        st2.workflowArchive.runs[0].status = .completed
        clk.now = clk.now.addingTimeInterval(60)
        await svc2.evaluateDueSchedules()
        #expect(st2.startedWorkflows.count == 1)

        // TC22: Upgrade W3 definition revision 1 -> 2 -> pauses schedule for reconfirmation!
        st2.workflowArchive.runs[1].status = .ended
        st2.workflowArchive.definitions[1].revision = 2
        clk.now = clk.now.addingTimeInterval(60)
        await svc2.evaluateDueSchedules()
        let pausedWF = try #require(try await svc2.showSchedule(id: wfSched.id))
        #expect(pausedWF.enabled == false)
        #expect(pausedWF.needsReconfirmation == true)

        // Reconfirm updates expectedRevision to 2!
        let reconfirmedWF = try await svc2.setEnabled(id: pausedWF.id, expectedRevision: pausedWF.revision, enabled: true, reconfirm: true)
        if case let .startWorkflow(action) = reconfirmedWF.action {
            #expect(action.expectedRevision == 2)
        } else {
            Issue.record("Expected workflow action")
        }
    }

    // MARK: - TC24: Notification deduplication & distinct eventType

    @Test
    func tc24NotificationsRespectPreferencesDeduplicateByEventIDAndNeverMasqueradeAsWorkflowPause() async throws {
        let hostID = UUID()
        let (store, service, state, clk, _) = Self.makeHarness(hostID: hostID)
        let agent = Self.makeInstance(hostID: hostID)
        state.instances = [agent]
        state.onSendMessage = { id, inst, txt in
            var m = AgentMessage(id: id, instance: inst, text: txt, now: clk.now)
            m.status = .running
            m.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "t24", transcriptPath: "/tmp/t", text: "")
            state.messageLedger[id] = m
        }

        // notifyOnCompletion == false -> success emits ZERO notifications.
        let silent = try await service.createSchedule(.init(
            name: "Quiet Success",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "quiet"),
            notifyOnCompletion: false
        ))
        // notifyOnCompletion == true -> success emits ONE notification with eventType "schedule.succeeded".
        let loud = try await service.createSchedule(.init(
            name: "Loud Success",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "loud"),
            notifyOnCompletion: true
        ))
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()

        #expect(!state.notifications.contains(where: { $0.scheduleID == silent.id }))
        let loudNotifs = state.notifications.filter { $0.scheduleID == loud.id }
        #expect(loudNotifs.count == 1)
        #expect(loudNotifs[0].eventType == "schedule.succeeded")

        // Claiming the exact same eventID again returns false (deduped across retries/reconnects).
        let secondClaim = try await store.claimNotificationEvent(eventID: loudNotifs[0].eventID)
        #expect(secondClaim == false)
    }

    // MARK: - TC19, TC21, TC31: Built-in preset options, workflow failure zero-extra-Run, OrbieDirectoryGuard

    @Test
    func tc19Tc21Tc31BuiltInPresetsFailureNoExtraRunAndOrbieDirectoryGuard() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID)
        let dev = Self.makeInstance(hostID: hostID, workingDirectory: "/work/repo", displayName: "Dev")
        let rev = Self.makeInstance(hostID: hostID, workingDirectory: "/work/repo", displayName: "Rev")
        let qa = Self.makeInstance(hostID: hostID, workingDirectory: "/work/repo", displayName: "QA")
        state.instances = [dev, rev, qa]
        let roomID = UUID()

        // Built-in feature preset with commit + acceptance + maxRounds!
        let feature = AgentWorkflowScenario.feature
        let presetSched = try await service.createSchedule(.init(
            name: "BuiltIn Feature Preset",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .startWorkflow(
                definitionID: feature.presetID,
                roomID: roomID,
                initialInputText: "Build feature X",
                presetOptions: AgentWorkflowPresetOptions(commit: true, acceptance: true, maximumRounds: 5),
                roleBindings: [
                    feature.leadRoleID: dev.target,
                    feature.reviewerRoleID: rev.target,
                    feature.qaRoleID: qa.target,
                ]
            )
        ))
        if case let .startWorkflow(wf) = presetSched.action {
            #expect(wf.presetOptions?.commit == true)
            #expect(wf.presetOptions?.acceptance == true)
            #expect(wf.presetOptions?.maximumRounds == 5)
            #expect(wf.pinnedRoleSnapshots.count == 3)
        } else {
            Issue.record("Expected workflow action")
        }

        // TC21: Workflow start rejection (e.g. approval/membership error) settles .failed with zero Run persisted.
        state.onStartWorkflow = { _ in
            throw AgentWorkflowError("Target Room membership verification failed.")
        }
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        let failedPreset = try #require(try await service.showSchedule(id: presetSched.id))
        #expect(failedPreset.lastRun?.outcome == .failed)
        #expect(failedPreset.activeRunID == nil)
        #expect(state.workflowArchive.runs.isEmpty)

        // TC31: OrbieDirectoryGuard blocks Orbie-owned Workflow auto-create inside Orbie's own role folder!
        state.orbieDir = "/Users/test/.ctrlx/orbie"
        let badOrbieWF = Self.makeCustomDefinition(hostID: hostID, autoCreateDir: "/Users/test/.ctrlx/orbie/subdir")
        state.workflowArchive.definitions.append(badOrbieWF)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.createSchedule(
                .init(
                    name: "Orbie Bad Dir",
                    trigger: .once(at: clk.now.addingTimeInterval(60)),
                    action: .startWorkflow(definitionID: badOrbieWF.id, roomID: roomID)
                ),
                ownerScope: .orbieManaged
            )
        }
    }

    // MARK: - R1: Serialized store mutations never lose concurrent inFlightFire

    @Test
    func r1ConcurrentStoreMutationsSerializeWithoutLosingInFlightFire() async throws {
        let hostID = UUID()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r1-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("Schedules/schedules.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        final class GateBox: @unchecked Sendable {
            let lock = NSLock()
            var suspendNext = false
            var enteredCont: CheckedContinuation<Void, Never>?
            var releaseCont: CheckedContinuation<Void, Never>?
            var writes = 0
        }
        let gate = GateBox()

        let store = AgentScheduleStore(
            fileURL: url,
            hostID: hostID,
            persistData: { data, dest in
                let shouldSuspend: Bool = gate.lock.withLock {
                    gate.writes += 1
                    if gate.suspendNext {
                        gate.suspendNext = false
                        return true
                    }
                    return false
                }
                if shouldSuspend {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let entered = gate.lock.withLock {
                            gate.releaseCont = cont
                            let e = gate.enteredCont
                            gate.enteredCont = nil
                            return e
                        }
                        entered?.resume()
                    }
                }
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: dest, options: .atomic)
            }
        )

        let t0 = Self.date(2027, 1, 4, 9, 0, 0)
        let agent = Self.makeInstance(hostID: hostID)
        let action = AgentScheduleAction.sendAgentMessage(.init(
            agentID: agent.agentID,
            displayName: agent.displayName,
            expectedPluginID: agent.pluginID,
            expectedConversationID: agent.conversationID,
            expectedWorkingDirectory: agent.workingDirectory,
            text: "ping"
        ))
        let schedA = try await store.insert(AgentSchedule(
            hostID: hostID,
            name: "Sched A",
            trigger: .interval(minutes: 15, anchor: t0),
            timeZoneID: "Asia/Shanghai",
            action: action,
            nextRunAt: t0.addingTimeInterval(900),
            createdAt: t0,
            updatedAt: t0
        ))
        let schedB = try await store.insert(AgentSchedule(
            hostID: hostID,
            name: "Sched B",
            trigger: .interval(minutes: 15, anchor: t0),
            timeZoneID: "Asia/Shanghai",
            action: action,
            nextRunAt: t0.addingTimeInterval(900),
            createdAt: t0,
            updatedAt: t0
        ))

        let fireID = UUID()
        gate.lock.withLock { gate.suspendNext = true }

        let taskA = Task {
            try await store.claimFire(
                id: schedA.id,
                expectedRevision: schedA.revision,
                fire: AgentScheduleInFlightFire(
                    fireID: fireID,
                    triggerKind: .scheduled,
                    scheduledFor: t0.addingTimeInterval(900),
                    claimedAt: t0.addingTimeInterval(900),
                    dispatchedAt: t0.addingTimeInterval(900),
                    phase: .dispatched,
                    dispatchedAction: action
                ),
                advanceNextRunAt: .some(t0.addingTimeInterval(1_800)),
                now: t0.addingTimeInterval(900)
            )
        }

        // Wait until A is inside `persistData`.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let alreadyEntered = gate.lock.withLock {
                if gate.releaseCont != nil { return true }
                gate.enteredCont = cont
                return false
            }
            if alreadyEntered { cont.resume() }
        }

        // Launch concurrent write for B while A is persisting.
        let taskB = Task {
            try await store.update(id: schedB.id, expectedRevision: schedB.revision, now: t0.addingTimeInterval(901)) { s in
                s.name = "Sched B Updated"
            }
        }
        try await Task.sleep(for: .milliseconds(30))

        // Release A; B must serialize after A and preserve A's inFlightFire & nextRunAt!
        let release = gate.lock.withLock {
            let c = gate.releaseCont
            gate.releaseCont = nil
            return c
        }
        release?.resume()

        _ = try await taskA.value
        _ = try await taskB.value

        // Reload fresh store from disk to verify neither A's fire nor B's rename was lost!
        let reloaded = AgentScheduleStore(fileURL: url, hostID: hostID)
        let persistedA = try #require(try await reloaded.schedule(id: schedA.id))
        let persistedB = try #require(try await reloaded.schedule(id: schedB.id))
        #expect(persistedA.inFlightFire?.fireID == fireID)
        #expect(persistedA.nextRunAt == t0.addingTimeInterval(1_800))
        #expect(persistedB.name == "Sched B Updated")
    }

    // MARK: - R2: Disable or reschedule during async preflight aborts claim with zero dispatch

    @Test
    func r2DisableOrEditDuringPreflightAbortsWithZeroDispatch() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID)
        let agent = Self.makeInstance(hostID: hostID)
        state.instances = [agent]

        let sched = try await service.createSchedule(.init(
            name: "Cancel Mid-Preflight",
            trigger: .interval(minutes: 10, anchor: clk.now),
            action: .sendAgentMessage(agentID: agent.agentID, text: "old")
        ))

        final class PauseBox: @unchecked Sendable {
            let lock = NSLock()
            var entered: CheckedContinuation<Void, Never>?
            var release: CheckedContinuation<Void, Never>?
            var didEnter = false
        }
        let pause = PauseBox()
        state.inspectedOverride = { inst in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let entered = pause.lock.withLock {
                    pause.didEnter = true
                    pause.release = cont
                    let e = pause.entered
                    pause.entered = nil
                    return e
                }
                entered?.resume()
            }
            return inst
        }

        clk.now = clk.now.addingTimeInterval(600)
        let evalTask = Task { await service.evaluateDueSchedules() }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already = pause.lock.withLock {
                if pause.didEnter { return true }
                pause.entered = cont
                return false
            }
            if already { cont.resume() }
        }

        // Disable the schedule while preflight is suspended!
        _ = try await service.setEnabled(id: sched.id, expectedRevision: sched.revision, enabled: false)

        let rel = pause.lock.withLock {
            let c = pause.release
            pause.release = nil
            return c
        }
        rel?.resume()
        await evalTask.value

        // Zero messages sent, schedule remains disabled with no inFlightFire!
        #expect(state.sentMessages.isEmpty)
        let latest = try #require(try await service.showSchedule(id: sched.id))
        #expect(latest.enabled == false)
        #expect(latest.inFlightFire == nil)
    }

    // MARK: - R3: Edit during deferred wait cancels old defer; mid-flight edit reconciles immutable snapshot

    @Test
    func r3EditDuringDeferredWaitCancelsOldDeferAndMidFlightReconcilesSnapshot() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID)
        var agentA = Self.makeInstance(hostID: hostID, conversationID: "conv-a", displayName: "Agent A", readiness: .busy)
        let agentB = Self.makeInstance(hostID: hostID, conversationID: "conv-b", displayName: "Agent B", readiness: .ready)
        state.instances = [agentA, agentB]

        // Subcase A: A is busy -> deferredWaiting; edit target to B & move trigger to tomorrow.
        let sched = try await service.createSchedule(.init(
            name: "Defer Edit",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agentA.agentID, text: "for A"),
            busyPolicy: .deferRetry(maxDelayMinutes: 10)
        ))
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        let deferred = try #require(try await service.showSchedule(id: sched.id))
        #expect(deferred.inFlightFire?.phase == .deferredWaiting)

        let tomorrow = clk.now.addingTimeInterval(86_400)
        let retargeted = try await service.updateSchedule(
            id: sched.id,
            expectedRevision: deferred.revision,
            draft: .init(
                name: "Defer Edit -> B",
                trigger: .once(at: tomorrow),
                action: .sendAgentMessage(agentID: agentB.agentID, text: "for B"),
                busyPolicy: .deferRetry(maxDelayMinutes: 10)
            )
        )
        #expect(retargeted.inFlightFire == nil)
        await service.evaluateDueSchedules()
        #expect(state.sentMessages.isEmpty)

        // Subcase B: Dispatched message to A (awaiting acceptance); user edits schedule target to B mid-flight.
        agentA.readiness = .ready
        state.instances = [agentA, agentB]
        let sched2 = try await service.createSchedule(.init(
            name: "Mid-Flight Edit",
            trigger: .interval(minutes: 15, anchor: clk.now),
            action: .sendAgentMessage(agentID: agentA.agentID, text: "to A")
        ))
        state.onSendMessage = { fireID, inst, text in
            var msg = AgentMessage(id: fireID, instance: inst, text: text, now: clk.now)
            msg.status = .awaitingAcceptance
            state.messageLedger[fireID] = msg
        }
        clk.now = clk.now.addingTimeInterval(900)
        await service.evaluateDueSchedules()
        let inFlight = try #require(try await service.showSchedule(id: sched2.id))
        let fireID = try #require(inFlight.inFlightFire?.fireID)
        #expect(inFlight.inFlightFire?.phase == .dispatched)

        // Edit schedule to target B while A's fire is still awaiting acceptance!
        _ = try await service.updateSchedule(
            id: sched2.id,
            expectedRevision: inFlight.revision,
            draft: .init(
                name: "Mid-Flight Edit -> B",
                trigger: .interval(minutes: 15, anchor: clk.now),
                action: .sendAgentMessage(agentID: agentB.agentID, text: "to B")
            )
        )

        // Now A confirms acceptance -> MUST reconcile `.succeeded` using immutable dispatchedAction (A)!
        var confirmed = try #require(state.messageLedger[fireID])
        confirmed.status = .running
        confirmed.nativeEvent = PluginWorkflowEvent(
            kind: .submitted,
            nativeTurnID: "turn-a-confirmed",
            transcriptPath: "/tmp/a.jsonl",
            text: ""
        )
        state.messageLedger[fireID] = confirmed
        clk.now = clk.now.addingTimeInterval(5)
        await service.evaluateDueSchedules()

        let settled = try #require(try await service.showSchedule(id: sched2.id))
        #expect(settled.inFlightFire == nil)
        #expect(settled.lastRun?.outcome == .succeeded)
        #expect(settled.lastRun?.targetAgentID == agentA.agentID)
    }

    // MARK: - R4 & R5: Ownership transfer on Orbie/Operator edits & OrbieDirectoryGuard on Operator schedules

    @Test
    func r4AndR5OwnershipIsolationAndOrbieDirectoryGuardAcrossAllEntrypoints() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID)
        let agentA = Self.makeInstance(hostID: hostID, conversationID: "conv-a", displayName: "Agent A")
        let agentB = Self.makeInstance(hostID: hostID, conversationID: "conv-b", displayName: "Agent B")
        state.instances = [agentA, agentB]
        let roomID = UUID()
        let scopeA = AgentScheduleOwnerScope.agentSelf(
            agentID: agentA.agentID,
            pluginID: agentA.pluginID,
            conversationID: agentA.conversationID
        )

        // R4: Agent A creates self-message -> Orbie updates target to B -> A loses control across all operations!
        let selfSched = try await service.createSchedule(
            .init(
                name: "Self A",
                trigger: .interval(minutes: 10, anchor: clk.now),
                action: .sendAgentMessage(agentID: agentA.agentID, text: "self")
            ),
            ownerScope: scopeA
        )
        let orbieRetargeted = try await service.updateSchedule(
            id: selfSched.id,
            expectedRevision: selfSched.revision,
            draft: .init(
                name: "Orbie -> B",
                trigger: .interval(minutes: 10, anchor: clk.now),
                action: .sendAgentMessage(agentID: agentB.agentID, text: "for B")
            ),
            callerScope: .orbieManaged
        )
        #expect(orbieRetargeted.ownerScope == .orbieManaged)
        await #expect(throws: AgentScheduleError.self) {
            _ = try await service.runNow(id: orbieRetargeted.id, expectedRevision: orbieRetargeted.revision, callerScope: scopeA)
        }
        await #expect(throws: AgentScheduleError.self) {
            _ = try await service.setEnabled(id: orbieRetargeted.id, expectedRevision: orbieRetargeted.revision, enabled: false, callerScope: scopeA)
        }
        await #expect(throws: AgentScheduleError.self) {
            _ = try await service.deleteSchedule(id: orbieRetargeted.id, expectedRevision: orbieRetargeted.revision, callerScope: scopeA)
        }

        // R5: Operator creates Workflow schedule with Auto-create inside Orbie's protected folder.
        // Orbie calling runNow, setEnabled(true), or update(enabled: true) MUST be blocked!
        state.orbieDir = "/Users/test/.ctrlx/orbie"
        let protectedWF = Self.makeCustomDefinition(hostID: hostID, autoCreateDir: "/Users/test/.ctrlx/orbie/nested")
        state.workflowArchive.definitions.append(protectedWF)
        let opSched = try await service.createSchedule(
            .init(
                name: "Op Protected AutoCreate",
                enabled: true,
                trigger: .once(at: clk.now.addingTimeInterval(3_600)),
                action: .startWorkflow(definitionID: protectedWF.id, roomID: roomID)
            ),
            ownerScope: .operatorManaged
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.runNow(id: opSched.id, expectedRevision: opSched.revision, callerScope: .orbieManaged)
        }
        #expect(state.startedWorkflows.isEmpty)

        let opDisabled = try await service.setEnabled(id: opSched.id, expectedRevision: opSched.revision, enabled: false, callerScope: .operatorManaged)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.setEnabled(id: opDisabled.id, expectedRevision: opDisabled.revision, enabled: true, callerScope: .orbieManaged)
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.updateSchedule(
                id: opDisabled.id,
                expectedRevision: opDisabled.revision,
                draft: .init(
                    name: "Orbie Enable Bypass",
                    enabled: true,
                    trigger: opDisabled.trigger,
                    action: .startWorkflow(definitionID: protectedWF.id, roomID: roomID)
                ),
                callerScope: .orbieManaged
            )
        }
    }

    // MARK: - R6: Routine metadata edits never silently accept target/revision drift or clear needsReconfirmation

    @Test
    func r6RoutineUpdatePreservesPinnedSnapshotAndNeedsReconfirmation() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID)
        let agent = Self.makeInstance(hostID: hostID)
        state.instances = [agent]
        let roomID = UUID()

        var def = Self.makeCustomDefinition(hostID: hostID, revision: 1, boundAgent: agent)
        state.workflowArchive.definitions = [def]

        let sched = try await service.createSchedule(.init(
            name: "Pinned v1",
            trigger: .interval(minutes: 10, anchor: clk.now),
            action: .startWorkflow(definitionID: def.id, roomID: roomID, initialInputText: "go")
        ))

        // Workflow changes to revision 2 BEFORE drift has been observed.
        def.revision = 2
        state.workflowArchive.definitions = [def]

        // Routine rename via `updateSchedule` MUST preserve pinned expectedRevision == 1!
        let renamed = try await service.updateSchedule(
            id: sched.id,
            expectedRevision: sched.revision,
            draft: .init(
                name: "Renamed Still v1",
                trigger: sched.trigger,
                action: .startWorkflow(definitionID: def.id, roomID: roomID, initialInputText: "go"),
                notifyOnCompletion: true
            )
        )
        if case let .startWorkflow(wf) = renamed.action {
            #expect(wf.expectedRevision == 1)
        } else {
            Issue.record("Expected workflow action")
        }

        // Next due fire detects revision 1 -> 2 drift and pauses with needsReconfirmation!
        clk.now = clk.now.addingTimeInterval(600)
        await service.evaluateDueSchedules()
        let paused = try #require(try await service.showSchedule(id: sched.id))
        #expect(paused.enabled == false)
        #expect(paused.needsReconfirmation == true)
        #expect(state.startedWorkflows.isEmpty)

        // Attempting to enable via routine update (without target change) MUST be rejected with needs_reconfirmation!
        await #expect(throws: AgentScheduleError.self) {
            _ = try await service.updateSchedule(
                id: paused.id,
                expectedRevision: paused.revision,
                draft: .init(
                    name: "Sneaky Enable",
                    enabled: true,
                    trigger: paused.trigger,
                    action: .startWorkflow(definitionID: def.id, roomID: roomID, initialInputText: "go")
                )
            )
        }
        // Disabled rename while paused preserves needsReconfirmation == true!
        let renamedWhilePaused = try await service.updateSchedule(
            id: paused.id,
            expectedRevision: paused.revision,
            draft: .init(
                name: "Still Paused Name",
                enabled: false,
                trigger: paused.trigger,
                action: .startWorkflow(definitionID: def.id, roomID: roomID, initialInputText: "go")
            )
        )
        #expect(renamedWhilePaused.needsReconfirmation == true)

        // Explicit enable(reconfirm: true) accepts revision 2 cleanly!
        let reconfirmed = try await service.setEnabled(id: renamedWhilePaused.id, expectedRevision: renamedWhilePaused.revision, enabled: true, reconfirm: true)
        #expect(reconfirmed.enabled == true)
        #expect(reconfirmed.needsReconfirmation == false)
        if case let .startWorkflow(wf) = reconfirmed.action {
            #expect(wf.expectedRevision == 2)
        }
    }

    // MARK: - R8 & R18: Overflow-safe duration parsing & strict AgentWorkflowTarget role_bindings contract

    @Test
    func r8OverflowTimeParamsAndR18RoleBindingsContract() throws {
        // R8: Multiplication overflow returns `invalid_params` cleanly instead of trapping.
        for badDelay in ["\(Int.max)s", "\(Int.max / 2)m", "\(Int.max / 2)h", "\(Int.max / 2)d"] {
            do {
                _ = try AgentScheduleRPCCodec.parseDelaySeconds(badDelay)
                Issue.record("Expected invalid_params for \(badDelay)")
            } catch let err as AgentScheduleError {
                #expect(err.code == "invalid_params")
            }
        }
        for badInterval in ["\(Int.max)m", "\(Int.max / 2)h", "\(Int.max / 2)d"] {
            do {
                _ = try AgentScheduleRPCCodec.parseRepeatingIntervalMinutes(badInterval)
                Issue.record("Expected invalid_params for \(badInterval)")
            } catch let err as AgentScheduleError {
                #expect(err.code == "invalid_params")
            }
        }

        // R18: Bare Agent ID string in role_bindings is rejected with actionable AgentWorkflowTarget guidance;
        // valid AgentWorkflowTarget JSON object decodes cleanly.
        let roleID = AgentWorkflowScenario.feature.leadRoleID
        let roomID = UUID()
        let badParams: [String: JSONValue] = [
            "name": .string("Bad Bindings"),
            "action_type": .string("workflow"),
            "definition_id": .string(AgentWorkflowScenario.feature.presetID.uuidString),
            "room_id": .string(roomID.uuidString),
            "daily": .string("09:00"),
            "role_bindings": .object([roleID.uuidString: .string("\(UUID().uuidString)/\(UUID().uuidString)")]),
        ]
        do {
            _ = try AgentScheduleRPCCodec.parseCreateDraft(badParams)
            Issue.record("Expected invalid_params for bare Agent ID string")
        } catch let err as AgentScheduleError {
            #expect(err.code == "invalid_params")
            #expect(err.localizedDescription.contains("AgentWorkflowTarget"))
        }

        let targetHost = UUID()
        let targetWin = UUID()
        let targetPane = UUID()
        let goodParams: [String: JSONValue] = [
            "name": .string("Good Bindings"),
            "action_type": .string("workflow"),
            "definition_id": .string(AgentWorkflowScenario.feature.presetID.uuidString),
            "room_id": .string(roomID.uuidString),
            "daily": .string("09:00"),
            "role_bindings": .object([
                roleID.uuidString: .object([
                    "hostID": .string(targetHost.uuidString),
                    "windowID": .string(targetWin.uuidString),
                    "paneID": .string(targetPane.uuidString),
                ]),
            ]),
        ]
        let draft = try AgentScheduleRPCCodec.parseCreateDraft(goodParams)
        if case let .startWorkflow(_, _, _, _, bindings, _, _, _, _, _) = draft.action {
            #expect(bindings[roleID] == AgentWorkflowTarget(hostID: targetHost, windowID: targetWin, paneID: targetPane))
        } else {
            Issue.record("Expected startWorkflow draft")
        }
    }

    // MARK: - R10: Deferred wait time is NOT counted against acceptance timeout budget

    @Test
    func r10DeferredWaitDoesNotConsumeAcceptanceTimeoutBudget() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID, acceptanceTimeoutSeconds: 35)
        var agent = Self.makeInstance(hostID: hostID, readiness: .busy)
        state.instances = [agent]

        let sched = try await service.createSchedule(.init(
            name: "Defer Then Async Accept",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "delayed"),
            busyPolicy: .deferRetry(maxDelayMinutes: 5)
        ))

        // Due at +60s -> busy -> deferredWaiting.
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        #expect(try await service.showSchedule(id: sched.id)?.inFlightFire?.phase == .deferredWaiting)

        // Wait 60 seconds (> 35s acceptanceTimeoutSeconds!), then Agent becomes ready and message stays awaitingAcceptance!
        clk.now = clk.now.addingTimeInterval(60)
        agent.readiness = .ready
        state.instances = [agent]
        state.onSendMessage = { fireID, inst, text in
            var msg = AgentMessage(id: fireID, instance: inst, text: text, now: clk.now)
            msg.status = .awaitingAcceptance
            state.messageLedger[fireID] = msg
        }
        await service.evaluateDueSchedules()

        // Immediately after dispatch, MUST remain `.dispatched` (NOT `.uncertain`!) because dispatch just happened!
        let dispatched = try #require(try await service.showSchedule(id: sched.id))
        #expect(dispatched.inFlightFire?.phase == .dispatched)
        #expect(dispatched.lastRun == nil)
        let fireID = try #require(dispatched.inFlightFire?.fireID)

        // 10 seconds later, native acceptance arrives -> settles `.succeeded`!
        clk.now = clk.now.addingTimeInterval(10)
        var accepted = try #require(state.messageLedger[fireID])
        accepted.status = .running
        accepted.nativeEvent = PluginWorkflowEvent(
            kind: .submitted,
            nativeTurnID: "turn-deferred-ok",
            transcriptPath: "/tmp/deferred.jsonl",
            text: ""
        )
        state.messageLedger[fireID] = accepted
        await service.evaluateDueSchedules()

        let settled = try #require(try await service.showSchedule(id: sched.id))
        #expect(settled.inFlightFire == nil)
        #expect(settled.lastRun?.outcome == .succeeded)
    }

    // MARK: - R11: Workflow bound Agent busy (local & remote) honors deferRetry instead of failing

    @Test
    func r11WorkflowBoundAgentBusyLocalAndRemoteHonorsDeferRetry() async throws {
        let hostID = UUID()
        let remoteHostID = UUID()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r11-\(UUID().uuidString)")
        let clk = MutableClock(now: Self.date(2027, 1, 4, 9, 0, 0))
        let state = HarnessState(hostID: hostID)

        final class RemoteBox: @unchecked Sendable {
            var roomInstances: [AgentWorkflowInstance] = []
            var availabilityError: Error?
        }
        let remoteBox = RemoteBox()

        let store = AgentScheduleStore(fileURL: dir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
        let service = AgentScheduleService(
            store: store,
            now: { clk.now },
            timeZone: { clk.timeZone },
            refreshInstances: { state.instances },
            inspectInstance: { $0 },
            checkMessageAvailability: { _, _ in
                if let err = remoteBox.availabilityError { throw err }
                return state.messageAvailability
            },
            hasLocalChatDraft: { _ in state.hasLocalDraft },
            sendTrackedMessage: { _, _, _ in },
            lookupMessage: { _ in nil },
            lookupWorkflowArchive: { state.workflowArchive },
            resolveRoomCatalog: { _ in remoteBox.roomInstances },
            startWorkflow: { req in
                state.startedWorkflows.append(req)
                let def: AgentWorkflowDefinition
                if let custom = state.workflowArchive.definitions.first(where: { $0.id == req.definitionID }) {
                    def = custom
                } else {
                    def = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID)
                }
                let run = AgentWorkflowRun(
                    id: req.requestID,
                    definition: def,
                    instances: Array(req.expectedInstances.values),
                    createdAt: clk.now,
                    authorizationExpiresAt: req.authorizationExpiresAt,
                    roomID: req.startRoomID
                )
                state.workflowArchive.runs.append(run)
                return run
            }
        )

        var localDev = Self.makeInstance(hostID: hostID, workingDirectory: "/work/repo", displayName: "Local Dev", readiness: .ready)
        var remoteRev = Self.makeInstance(hostID: remoteHostID, workingDirectory: "/work/repo", displayName: "Remote Rev", readiness: .ready)
        state.instances = [localDev]
        remoteBox.roomInstances = [remoteRev]
        let roomID = UUID()
        let feature = AgentWorkflowScenario.feature

        let sched = try await service.createSchedule(.init(
            name: "Cross-Host Defer WF",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .startWorkflow(
                definitionID: feature.presetID,
                roomID: roomID,
                initialInputText: "ship",
                roleBindings: [
                    feature.leadRoleID: localDev.target,
                    feature.reviewerRoleID: remoteRev.target,
                ]
            ),
            busyPolicy: .deferRetry(maxDelayMinutes: 10)
        ))

        // 1. Local dev is busy -> defers with ZERO runs started.
        localDev.readiness = .busy
        state.instances = [localDev]
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        #expect(state.startedWorkflows.isEmpty)
        #expect(try await service.showSchedule(id: sched.id)?.inFlightFire?.phase == .deferredWaiting)

        // 2. Local dev has local chat draft -> still deferred.
        localDev.readiness = .ready
        state.instances = [localDev]
        state.hasLocalDraft = true
        clk.now = clk.now.addingTimeInterval(30)
        await service.evaluateDueSchedules()
        #expect(state.startedWorkflows.isEmpty)

        // 3. Availability check throws -> treated as busy (NOT swallowed!) -> still deferred.
        state.hasLocalDraft = false
        remoteBox.availabilityError = AgentScheduleError("temporary check failure")
        clk.now = clk.now.addingTimeInterval(30)
        await service.evaluateDueSchedules()
        #expect(state.startedWorkflows.isEmpty)

        // 4. Remote reviewer is awaitingHuman -> still deferred with ZERO runs started.
        remoteBox.availabilityError = nil
        remoteRev.readiness = .awaitingHuman
        remoteBox.roomInstances = [remoteRev]
        clk.now = clk.now.addingTimeInterval(30)
        await service.evaluateDueSchedules()
        #expect(state.startedWorkflows.isEmpty)

        // 5. Both become ready -> starts ONCE and succeeds!
        remoteRev.readiness = .ready
        remoteBox.roomInstances = [remoteRev]
        clk.now = clk.now.addingTimeInterval(30)
        await service.evaluateDueSchedules()
        #expect(state.startedWorkflows.count == 1)
        let settled = try #require(try await service.showSchedule(id: sched.id))
        #expect(settled.lastRun?.outcome == .succeeded)
        #expect(settled.enabled == false)
    }

    // MARK: - R12 & R13: Manual Run Now defer preserves nextRunAt; Run Now enforces hostReady startup gate

    @Test
    func r12AndR13ManualRunNowPreservesNextRunAtAndRespectsHostStartupGate() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID, deferUntilHostReady: true)
        var agent = Self.makeInstance(hostID: hostID, readiness: .ready)
        state.instances = [agent]

        // Hourly schedule anchored at 09:00 -> nextRunAt is 10:00.
        let sched = try await service.createSchedule(.init(
            name: "Hourly Guarded",
            trigger: .interval(minutes: 60, anchor: clk.now),
            action: .sendAgentMessage(agentID: agent.agentID, text: "hourly"),
            busyPolicy: .deferRetry(maxDelayMinutes: 5)
        ))
        let tenOClock = clk.now.addingTimeInterval(3_600)
        #expect(sched.nextRunAt == tenOClock)

        // R13: Before `markHostStartupReady()`, `runNow` MUST be rejected with `starting` and zero dispatch!
        do {
            _ = try await service.runNow(id: sched.id, expectedRevision: sched.revision)
            Issue.record("Expected runNow to reject while hostReady == false")
        } catch let err as AgentScheduleError {
            #expect(err.code == "starting")
        }
        #expect(state.sentMessages.isEmpty)

        // Open startup gate cleanly.
        await service.markHostStartupReady()

        // R12: At 09:59, Agent is busy -> manual `runNow` enters deferredWaiting (deadline 10:04).
        agent.readiness = .busy
        state.instances = [agent]
        clk.now = tenOClock.addingTimeInterval(-60) // 09:59
        let (afterManual, manualRec) = try await service.runNow(id: sched.id, expectedRevision: sched.revision)
        #expect(manualRec == nil)
        #expect(afterManual.inFlightFire?.phase == .deferredWaiting)
        #expect(afterManual.inFlightFire?.triggerKind == .manual)
        #expect(afterManual.nextRunAt == tenOClock)

        // At 10:00 (scheduled tick passed while manual defer still waiting) -> nextRunAt MUST remain 10:00!
        clk.now = tenOClock
        await service.evaluateDueSchedules()
        let atTen = try #require(try await service.showSchedule(id: sched.id))
        #expect(atTen.nextRunAt == tenOClock)

        // R1/R12 (Round 5): At 10:01 (after 10:00 passed, while manual defer still waiting), a rename-only
        // `updateSchedule` MUST preserve `nextRunAt == 10:00` instead of swallowing the pending 10:00 tick!
        clk.now = tenOClock.addingTimeInterval(60) // 10:01
        let renamedAt1001 = try await service.updateSchedule(
            id: sched.id,
            expectedRevision: atTen.revision,
            draft: .init(
                name: "Hourly Guarded Renamed",
                enabled: true,
                trigger: atTen.trigger,
                action: .sendAgentMessage(agentID: agent.agentID, text: "hourly"),
                busyPolicy: .deferRetry(maxDelayMinutes: 5)
            )
        )
        #expect(renamedAt1001.nextRunAt == tenOClock)
        #expect(renamedAt1001.inFlightFire?.phase == .deferredWaiting)
        #expect(renamedAt1001.inFlightFire?.triggerKind == .manual)

        // At 10:04 manual defer expires -> `.skipped`, and nextRunAt STILL 10:00!
        clk.now = tenOClock.addingTimeInterval(240)
        await service.evaluateDueSchedules()
        let afterManualExpire = try #require(try await service.showSchedule(id: sched.id))
        #expect(afterManualExpire.inFlightFire == nil)
        #expect(afterManualExpire.lastRun?.triggerKind == .manual)
        #expect(afterManualExpire.lastRun?.outcome == .skipped)
        #expect(afterManualExpire.nextRunAt == tenOClock)

        // R1/R12 (Round 6): After manual defer settled (`inFlightFire == nil`) and BEFORE the next poll
        // catches up 10:00, a rename-only `updateSchedule` MUST still preserve the unconsumed 10:00 tick!
        let renamedAfterExpire = try await service.updateSchedule(
            id: sched.id,
            expectedRevision: afterManualExpire.revision,
            draft: .init(
                name: "Hourly Guarded Renamed Post-Expire",
                enabled: true,
                trigger: afterManualExpire.trigger,
                action: .sendAgentMessage(agentID: agent.agentID, text: "hourly"),
                busyPolicy: .deferRetry(maxDelayMinutes: 5)
            )
        )
        #expect(renamedAfterExpire.nextRunAt == tenOClock)
        #expect(renamedAfterExpire.inFlightFire == nil)

        // Agent becomes ready -> next evaluation catches up the 10:00 scheduled tick!
        agent.readiness = .ready
        state.instances = [agent]
        state.onSendMessage = { fireID, inst, text in
            var msg = AgentMessage(id: fireID, instance: inst, text: text, now: clk.now)
            msg.status = .running
            msg.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "t-10am", transcriptPath: "/tmp/10am.jsonl", text: "")
            state.messageLedger[fireID] = msg
        }
        await service.evaluateDueSchedules()
        #expect(state.sentMessages.count == 1)
        let afterCatchUp = try #require(try await service.showSchedule(id: sched.id))
        #expect(afterCatchUp.lastRun?.triggerKind == .scheduled)
        #expect(afterCatchUp.lastRun?.outcome == .succeeded)
        #expect(afterCatchUp.nextRunAt == tenOClock.addingTimeInterval(3_600))

        // R1/R12/R3 (Round 7): Retargeting A -> B at 10:01 (during manual defer) OR at 10:04 (after manual defer expires,
        // before catch-up) MUST NOT keep the expired 10:00 tick for new Agent B — advances cleanly to 11:00 with ZERO early dispatch!
        for retargetAt in ["10:01-during-defer", "10:04-post-expire"] {
            let (_, rService, rState, rClk, _) = Self.makeHarness(hostID: hostID)
            var agentA = Self.makeInstance(hostID: hostID, conversationID: "conv-r7-a", displayName: "Agent A", readiness: .ready)
            let agentB = Self.makeInstance(hostID: hostID, conversationID: "conv-r7-b", displayName: "Agent B", readiness: .ready)
            rState.instances = [agentA, agentB]

            let anchor = rClk.now
            let rTen = anchor.addingTimeInterval(3_600)
            let rEleven = rTen.addingTimeInterval(3_600)
            let rSched = try await rService.createSchedule(.init(
                name: "Retarget \(retargetAt)",
                trigger: .interval(minutes: 60, anchor: anchor),
                action: .sendAgentMessage(agentID: agentA.agentID, text: "hourly"),
                busyPolicy: .deferRetry(maxDelayMinutes: 5)
            ))
            #expect(rSched.nextRunAt == rTen)

            // 09:59: A is busy -> manual Run Now enters deferredWaiting until 10:04.
            agentA.readiness = .busy
            rState.instances = [agentA, agentB]
            rClk.now = rTen.addingTimeInterval(-60)
            let (manualDef, _) = try await rService.runNow(id: rSched.id, expectedRevision: rSched.revision)
            #expect(manualDef.inFlightFire?.phase == .deferredWaiting)

            let revForRetarget: Int
            if retargetAt == "10:01-during-defer" {
                rClk.now = rTen.addingTimeInterval(60) // 10:01
                revForRetarget = manualDef.revision
            } else {
                rClk.now = rTen.addingTimeInterval(240) // 10:04 -> manual defer expires cleanly
                await rService.evaluateDueSchedules()
                let expired = try #require(try await rService.showSchedule(id: rSched.id))
                #expect(expired.inFlightFire == nil && expired.nextRunAt == rTen)
                revForRetarget = expired.revision
            }

            // Change target from A -> ready Agent B (keeping hourly trigger).
            let retargeted = try await rService.updateSchedule(
                id: rSched.id,
                expectedRevision: revForRetarget,
                draft: .init(
                    name: "Retargeted to B",
                    enabled: true,
                    trigger: rSched.trigger,
                    action: .sendAgentMessage(agentID: agentB.agentID, text: "hourly"),
                    busyPolicy: .deferRetry(maxDelayMinutes: 5)
                )
            )
            #expect(retargeted.inFlightFire == nil)
            #expect(retargeted.nextRunAt == rEleven)

            // Polling immediately at 10:01 / 10:04 MUST send ZERO premature messages to B!
            rState.onSendMessage = { fireID, inst, text in
                var msg = AgentMessage(id: fireID, instance: inst, text: text, now: rClk.now)
                msg.status = .running
                msg.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "t-11am", transcriptPath: "/tmp/11am.jsonl", text: "")
                rState.messageLedger[fireID] = msg
            }
            await rService.evaluateDueSchedules()
            #expect(rState.sentMessages.isEmpty)

            // At 11:00 -> fires ONCE to Agent B!
            rClk.now = rEleven
            await rService.evaluateDueSchedules()
            #expect(rState.sentMessages.count == 1)
            #expect(rState.sentMessages[0].1.agentID == agentB.agentID)
        }
    }

    // MARK: - R14: Stale concurrent reconciliation never overwrites settled success or duplicates notification

    @Test
    func r14ConcurrentReconciliationNeverOverwritesSettledSuccess() async throws {
        let hostID = UUID()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r14-\(UUID().uuidString)")
        let clk = MutableClock(now: Self.date(2027, 1, 4, 9, 0, 0))
        let agent = Self.makeInstance(hostID: hostID)

        final class RaceBox: @unchecked Sendable {
            let lock = NSLock()
            var lookupCount = 0
            var suspendFirstTimeoutLookup = false
            var enteredCont: CheckedContinuation<Void, Never>?
            var releaseCont: CheckedContinuation<Void, Never>?
            var entered = false
            var message: AgentMessage?
            var notifications: [AgentScheduleNotificationEvent] = []
        }
        let race = RaceBox()

        let store = AgentScheduleStore(fileURL: dir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
        let service = AgentScheduleService(
            store: store,
            now: { clk.now },
            timeZone: { clk.timeZone },
            acceptanceTimeoutSeconds: 35,
            refreshInstances: { [agent] },
            inspectInstance: { $0 },
            checkMessageAvailability: { _, _ in nil },
            sendTrackedMessage: { fireID, inst, text in
                race.lock.withLock {
                    var msg = AgentMessage(id: fireID, instance: inst, text: text, now: clk.now)
                    msg.status = .awaitingAcceptance
                    race.message = msg
                }
            },
            lookupMessage: { _ in
                let (shouldSuspend, snapshot): (Bool, AgentMessage?) = race.lock.withLock {
                    race.lookupCount += 1
                    let msg = race.message
                    if race.suspendFirstTimeoutLookup {
                        race.suspendFirstTimeoutLookup = false
                        return (true, msg)
                    }
                    return (false, msg)
                }
                if shouldSuspend {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let e = race.lock.withLock {
                            race.entered = true
                            race.releaseCont = cont
                            let c = race.enteredCont
                            race.enteredCont = nil
                            return c
                        }
                        e?.resume()
                    }
                }
                return snapshot
            },
            lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [], runs: []) },
            startWorkflow: { _ in throw AgentScheduleError("unused") },
            deliverNotification: { event in
                race.lock.withLock { race.notifications.append(event) }
            }
        )

        let sched = try await service.createSchedule(.init(
            name: "Race Reconcile",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "hi"),
            notifyOnCompletion: true,
            notifyOnFailure: true
        ))

        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        let dispatched = try #require(try await service.showSchedule(id: sched.id))
        let fireID = try #require(dispatched.inFlightFire?.fireID)

        // Advance past 35s timeout and suspend the first stale lookup (which saw `.awaitingAcceptance`).
        clk.now = clk.now.addingTimeInterval(40)
        race.lock.withLock { race.suspendFirstTimeoutLookup = true }
        let staleTask = Task { await service.evaluateDueSchedules() }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already = race.lock.withLock {
                if race.entered { return true }
                race.enteredCont = cont
                return false
            }
            if already { cont.resume() }
        }

        // Meanwhile, real native receipt arrives and second concurrent reconciliation settles `.succeeded`!
        race.lock.withLock {
            race.message?.status = .running
            race.message?.nativeEvent = PluginWorkflowEvent(
                kind: .submitted,
                nativeTurnID: "t-win",
                transcriptPath: "/tmp/win.jsonl",
                text: ""
            )
        }
        await service.handleMessageUpdated(messageID: fireID)

        // Now release stale timeout lookup!
        let rel = race.lock.withLock {
            let c = race.releaseCont
            race.releaseCont = nil
            return c
        }
        rel?.resume()
        await staleTask.value

        let finalSched = try #require(try await service.showSchedule(id: sched.id))
        #expect(finalSched.recentRuns.count == 1)
        #expect(finalSched.lastRun?.outcome == .succeeded)
        let notifs = race.lock.withLock { race.notifications }
        #expect(notifs.count == 1)
        #expect(notifs[0].outcome == AgentScheduleRunOutcome.succeeded)
    }

    // MARK: - R1 (Round 2): Atomic timezone sync never overwrites concurrent reschedule

    @Test
    func r1TimezoneSyncDoesNotOverwriteConcurrentReschedule() async throws {
        let hostID = UUID()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r1-tz-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("Schedules/schedules.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let clk = MutableClock(now: Self.date(2027, 1, 4, 9, 0, 0, tzID: "Asia/Shanghai"), timeZone: TimeZone(identifier: "Asia/Shanghai")!)
        let agent = Self.makeInstance(hostID: hostID)

        final class SyncGate: @unchecked Sendable {
            let lock = NSLock()
            var suspendNext = false
            var entered = false
            var enteredCont: CheckedContinuation<Void, Never>?
            var releaseCont: CheckedContinuation<Void, Never>?
        }
        let gate = SyncGate()
        let store = AgentScheduleStore(
            fileURL: url,
            hostID: hostID,
            persistData: { data, dest in
                let shouldSuspend = gate.lock.withLock {
                    if gate.suspendNext {
                        gate.suspendNext = false
                        return true
                    }
                    return false
                }
                if shouldSuspend {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let e = gate.lock.withLock {
                            gate.entered = true
                            gate.releaseCont = cont
                            let c = gate.enteredCont
                            gate.enteredCont = nil
                            return c
                        }
                        e?.resume()
                    }
                }
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: dest, options: .atomic)
            }
        )
        let service = AgentScheduleService(
            store: store,
            now: { clk.now },
            timeZone: { clk.timeZone },
            refreshInstances: { [agent] },
            inspectInstance: { $0 },
            checkMessageAvailability: { _, _ in nil },
            sendTrackedMessage: { _, _, _ in },
            lookupMessage: { _ in nil },
            lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [], runs: []) },
            startWorkflow: { _ in throw AgentScheduleError("unused") }
        )

        let schedA = try await service.createSchedule(.init(
            name: "Daily A",
            trigger: .daily(hour: 10, minute: 0),
            action: .sendAgentMessage(agentID: agent.agentID, text: "a")
        ))
        let schedB = try await service.createSchedule(.init(
            name: "Daily B",
            trigger: .daily(hour: 10, minute: 0),
            action: .sendAgentMessage(agentID: agent.agentID, text: "b")
        ))

        // Switch Host timezone to America/New_York; suspend B's concurrent reschedule (10:00 -> 15:00)
        // in `persistData`, and launch `listSchedules()` TZ sync concurrently while B's reschedule holds the lock!
        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        clk.timeZone = newYork
        gate.lock.withLock { gate.suspendNext = true }
        let rescheduleTask = Task {
            try await service.updateSchedule(
                id: schedB.id,
                expectedRevision: schedB.revision,
                draft: .init(
                    name: "Daily B 15:00",
                    trigger: .daily(hour: 15, minute: 0),
                    action: .sendAgentMessage(agentID: agent.agentID, text: "b")
                )
            )
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already = gate.lock.withLock {
                if gate.entered { return true }
                gate.enteredCont = cont
                return false
            }
            if already { cont.resume() }
        }

        // Queue timezone sync while reschedule B is mid-persist (still holding FIFO lock).
        let syncTask = Task { try await service.listSchedules() }
        try await Task.sleep(for: .milliseconds(25))

        // Release reschedule B -> both complete sequentially without stale-snapshot overwrite!
        let rel = gate.lock.withLock {
            let c = gate.releaseCont
            gate.releaseCont = nil
            return c
        }
        rel?.resume()
        _ = try await rescheduleTask.value
        _ = try await syncTask.value

        let finalA = try #require(try await service.showSchedule(id: schedA.id))
        let finalB = try #require(try await service.showSchedule(id: schedB.id))
        #expect(finalA.timeZoneID == newYork.identifier)
        #expect(finalB.timeZoneID == newYork.identifier)
        #expect(finalB.trigger == .daily(hour: 15, minute: 0))
        #expect(finalB.nextRunAt == AgentScheduleTrigger.daily(hour: 15, minute: 0).nextFireDate(after: clk.now, in: newYork))

        // Now also verify the opposite order: TZ sync to Los Angeles suspended in persistData rejects
        // a concurrent stale-revision edit on B cleanly with `conflict` instead of losing the edit.
        let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
        clk.timeZone = losAngeles
        gate.lock.withLock {
            gate.entered = false
            gate.suspendNext = true
        }
        let laSyncTask = Task { try await service.listSchedules() }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already = gate.lock.withLock {
                if gate.entered { return true }
                gate.enteredCont = cont
                return false
            }
            if already { cont.resume() }
        }
        let staleEditTask = Task {
            try await service.updateSchedule(
                id: schedB.id,
                expectedRevision: finalB.revision,
                draft: .init(
                    name: "Stale Edit",
                    trigger: .daily(hour: 16, minute: 0),
                    action: .sendAgentMessage(agentID: agent.agentID, text: "b")
                )
            )
        }
        try await Task.sleep(for: .milliseconds(25))
        let rel2 = gate.lock.withLock {
            let c = gate.releaseCont
            gate.releaseCont = nil
            return c
        }
        rel2?.resume()
        _ = try await laSyncTask.value
        do {
            _ = try await staleEditTask.value
            Issue.record("Expected stale edit against concurrent timezone sync to fail with conflict")
        } catch let err as AgentScheduleError {
            #expect(err.code == "revision_conflict")
        }
        let laB = try #require(try await service.showSchedule(id: schedB.id))
        #expect(laB.timeZoneID == losAngeles.identifier)
        #expect(laB.nextRunAt == AgentScheduleTrigger.daily(hour: 15, minute: 0).nextFireDate(after: clk.now, in: losAngeles))
    }

    // MARK: - R2 (Round 2 & 3): shutdown() during preflight OR claimFire prevents dispatch across scheduled, deferred, manual, and workflow paths

    @Test
    func r2ShutdownDuringPreflightPreventsClaimsAcrossScheduledDeferredAndRunNow() async throws {
        let hostID = UUID()
        let agent = Self.makeInstance(hostID: hostID)

        final class Gate: @unchecked Sendable {
            let lock = NSLock()
            var suspend = false
            var entered = false
            var enteredCont: CheckedContinuation<Void, Never>?
            var releaseCont: CheckedContinuation<Void, Never>?

            func reset(suspend: Bool) {
                lock.withLock {
                    self.suspend = suspend
                    self.entered = false
                    self.enteredCont = nil
                    self.releaseCont = nil
                }
            }

            func waitPoint() async {
                let shouldWait = lock.withLock {
                    if suspend {
                        suspend = false
                        return true
                    }
                    return false
                }
                guard shouldWait else { return }
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let e = lock.withLock {
                        entered = true
                        releaseCont = cont
                        let c = enteredCont
                        enteredCont = nil
                        return c
                    }
                    e?.resume()
                }
            }

            func waitUntilEntered() async {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let already = lock.withLock {
                        if entered { return true }
                        enteredCont = cont
                        return false
                    }
                    if already { cont.resume() }
                }
            }

            func release() {
                let rel = lock.withLock {
                    let c = releaseCont
                    releaseCont = nil
                    return c
                }
                rel?.resume()
            }
        }

        // Subcase 1: Manual `runNow` suspended during preflight -> shutdown() aborts with `shutting_down`, zero claims/sends.
        do {
            let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID)
            state.instances = [agent]
            let sched = try await service.createSchedule(.init(
                name: "Manual Preflight Shutdown",
                trigger: .once(at: clk.now.addingTimeInterval(600)),
                action: .sendAgentMessage(agentID: agent.agentID, text: "no-send")
            ))
            let gate = Gate()
            gate.reset(suspend: true)
            state.inspectedOverride = { inst in
                await gate.waitPoint()
                return inst
            }
            let task = Task { try await service.runNow(id: sched.id, expectedRevision: sched.revision) }
            await gate.waitUntilEntered()
            await service.shutdown()
            gate.release()
            do {
                _ = try await task.value
                Issue.record("Expected shutting_down error")
            } catch let err as AgentScheduleError {
                #expect(err.code == "shutting_down")
            }
            #expect(state.sentMessages.isEmpty)
            let after = try #require(try await service.showSchedule(id: sched.id))
            #expect(after.enabled == true && after.inFlightFire == nil && after.revision == sched.revision)
        }

        // Subcase 2: Scheduled, Deferred->Dispatched, AND Manual `runNow` suspended INSIDE `store.claimFire` persistence
        // -> shutdown() prevents ANY subsequent sendTrackedMessage / startWorkflow dispatch!
        for mode in ["scheduled", "deferred", "manual"] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r2-\(mode)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let clk = MutableClock(now: Self.date(2027, 1, 4, 9, 0, 0))
            let persistGate = Gate()
            let sentCount = LockIsolated(0)
            let currentAgent = LockIsolated(agent)
            let store = AgentScheduleStore(
                fileURL: dir.appendingPathComponent("Schedules/schedules.json"),
                hostID: hostID,
                persistData: { data, dest in
                    await persistGate.waitPoint()
                    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: dest, options: .atomic)
                }
            )
            let service = AgentScheduleService(
                store: store,
                now: { clk.now },
                timeZone: { clk.timeZone },
                refreshInstances: { [currentAgent.value] },
                inspectInstance: { $0 },
                checkMessageAvailability: { _, _ in nil },
                sendTrackedMessage: { _, _, _ in
                    sentCount.withValue { $0 += 1 }
                },
                lookupMessage: { _ in nil },
                lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [], runs: []) },
                startWorkflow: { _ in throw AgentScheduleError("unused") }
            )

            let sched = try await service.createSchedule(.init(
                name: "ClaimFire Shutdown \(mode)",
                trigger: .once(at: clk.now.addingTimeInterval(60)),
                action: .sendAgentMessage(agentID: agent.agentID, text: "no-send"),
                busyPolicy: .deferRetry(maxDelayMinutes: 5)
            ))

            if mode == "deferred" {
                currentAgent.withValue { $0.readiness = .busy }
                clk.now = clk.now.addingTimeInterval(60)
                await service.evaluateDueSchedules()
                #expect(try await service.showSchedule(id: sched.id)?.inFlightFire?.phase == .deferredWaiting)
                currentAgent.withValue { $0.readiness = .ready }
                clk.now = clk.now.addingTimeInterval(30)
            } else if mode == "scheduled" {
                clk.now = clk.now.addingTimeInterval(60)
            }

            // Suspend the upcoming `claimFire` write.
            persistGate.reset(suspend: true)
            let triggerTask: Task<Void, Never>
            if mode == "manual" {
                triggerTask = Task {
                    do {
                        _ = try await service.runNow(id: sched.id, expectedRevision: sched.revision)
                        Issue.record("Expected manual runNow to throw shutting_down after claimFire")
                    } catch let err as AgentScheduleError {
                        #expect(err.code == "shutting_down")
                    } catch {
                        Issue.record("Unexpected error: \(error)")
                    }
                }
            } else {
                triggerTask = Task { await service.evaluateDueSchedules() }
            }

            await persistGate.waitUntilEntered()
            await service.shutdown()
            persistGate.release()
            await triggerTask.value

            #expect(sentCount.value == 0)
        }
    }

    // MARK: - R4 (Round 2): Concurrent ownership transfer blocks stale Agent mutations even with target revision

    @Test
    func r4ConcurrentOwnershipTransferBlocksStaleAgentEvenWithNextRevision() async throws {
        let hostID = UUID()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r4-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("Schedules/schedules.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let clk = MutableClock(now: Self.date(2027, 1, 4, 9, 0, 0))
        let agentA = Self.makeInstance(hostID: hostID, conversationID: "conv-a", displayName: "Agent A")
        let agentB = Self.makeInstance(hostID: hostID, conversationID: "conv-b", displayName: "Agent B")
        let scopeA = AgentScheduleOwnerScope.agentSelf(agentID: agentA.agentID, pluginID: agentA.pluginID, conversationID: agentA.conversationID)

        final class PersistGate: @unchecked Sendable {
            let lock = NSLock()
            var suspendNext = false
            var entered = false
            var enteredCont: CheckedContinuation<Void, Never>?
            var releaseCont: CheckedContinuation<Void, Never>?
        }
        let gate = PersistGate()
        let store = AgentScheduleStore(
            fileURL: url,
            hostID: hostID,
            persistData: { data, dest in
                let shouldSuspend = gate.lock.withLock {
                    if gate.suspendNext {
                        gate.suspendNext = false
                        return true
                    }
                    return false
                }
                if shouldSuspend {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let e = gate.lock.withLock {
                            gate.entered = true
                            gate.releaseCont = cont
                            let c = gate.enteredCont
                            gate.enteredCont = nil
                            return c
                        }
                        e?.resume()
                    }
                }
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: dest, options: .atomic)
            }
        )
        let service = AgentScheduleService(
            store: store,
            now: { clk.now },
            timeZone: { clk.timeZone },
            refreshInstances: { [agentA, agentB] },
            inspectInstance: { $0 },
            checkMessageAvailability: { _, _ in nil },
            sendTrackedMessage: { _, _, _ in },
            lookupMessage: { _ in nil },
            lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [], runs: []) },
            startWorkflow: { _ in throw AgentScheduleError("unused") }
        )

        let selfSched = try await service.createSchedule(
            .init(
                name: "Self A",
                trigger: .interval(minutes: 10, anchor: clk.now),
                action: .sendAgentMessage(agentID: agentA.agentID, text: "self")
            ),
            ownerScope: scopeA
        )
        #expect(selfSched.revision == 1)

        // Suspend Orbie's update retargeting A -> B (will commit revision 2 with ownerScope = .orbieManaged).
        gate.lock.withLock { gate.suspendNext = true }
        let orbieTask = Task {
            try await service.updateSchedule(
                id: selfSched.id,
                expectedRevision: 1,
                draft: .init(
                    name: "Orbie Owned B",
                    trigger: selfSched.trigger,
                    action: .sendAgentMessage(agentID: agentB.agentID, text: "for B")
                ),
                callerScope: .orbieManaged
            )
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already = gate.lock.withLock {
                if gate.entered { return true }
                gate.enteredCont = cont
                return false
            }
            if already { cont.resume() }
        }

        // While Orbie is mid-persist (cache still sees revision 1 / ownerScope A), Agent A tries to queue
        // delete/disable with guessed target revision 2! MUST be rejected immediately by revision-bound auth!
        await #expect(throws: AgentScheduleError.self) {
            _ = try await service.deleteSchedule(id: selfSched.id, expectedRevision: 2, callerScope: scopeA)
        }
        await #expect(throws: AgentScheduleError.self) {
            _ = try await service.setEnabled(id: selfSched.id, expectedRevision: 2, enabled: false, callerScope: scopeA)
        }

        // Release Orbie's write -> Orbie succeeds and Agent A STILL cannot touch revision 2!
        let rel = gate.lock.withLock {
            let c = gate.releaseCont
            gate.releaseCont = nil
            return c
        }
        rel?.resume()
        let transferred = try await orbieTask.value
        #expect(transferred.revision == 2)
        #expect(transferred.ownerScope == .orbieManaged)
        await #expect(throws: AgentScheduleError.self) {
            _ = try await service.deleteSchedule(id: selfSched.id, expectedRevision: 2, callerScope: scopeA)
        }
    }

    // MARK: - R7 (Round 2): Pre-write chat draft busy abort leaves zero writes & honors skip / deferRetry

    @Test
    func r7PreWriteBusyDraftAbortHonorsSkipAndDeferRetryForMessagesAndWorkflows() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID)
        let agent = Self.makeInstance(hostID: hostID)
        state.instances = [agent]

        // Subcase A (.skip): late draft appears right before write -> `.skipped` (NOT `.failed`), zero terminal writes!
        let skipSched = try await service.createSchedule(.init(
            name: "Late Draft Skip",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "hello"),
            busyPolicy: .skip
        ))
        state.onSendMessage = { _, _, _ in
            throw AgentSchedulePreWriteBusyError("Target Agent Agent A1 has an unsent local chat draft.")
        }
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        let afterSkip = try #require(try await service.showSchedule(id: skipSched.id))
        #expect(afterSkip.lastRun?.outcome == .skipped)
        #expect(afterSkip.inFlightFire == nil)

        // Subcase B (.deferRetry): Window 2 abort with zero-write `.failed` AgentMessage record reverts to `.deferredWaiting`
        // with a fresh retry fireID, restores one-shot `enabled == true`, and delivers once draft clears!
        let deferSched = try await service.createSchedule(.init(
            name: "Late Draft Defer",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "deferred"),
            busyPolicy: .deferRetry(maxDelayMinutes: 5)
        ))
        let firstAttemptSeen = LockIsolated(false)
        state.onSendMessage = { fireID, inst, text in
            if !firstAttemptSeen.value {
                firstAttemptSeen.setValue(true)
                var abortedMsg = AgentMessage(id: fireID, instance: inst, text: text, now: clk.now)
                abortedMsg.status = .failed
                abortedMsg.issue = "unsent local chat draft"
                state.messageLedger[fireID] = abortedMsg
                throw AgentSchedulePreWriteBusyError("Target Agent Agent A1 has an unsent local chat draft.")
            }
            var okMsg = AgentMessage(id: fireID, instance: inst, text: text, now: clk.now)
            okMsg.status = .running
            okMsg.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "turn-after-draft", transcriptPath: "/tmp/t.jsonl", text: "")
            state.messageLedger[fireID] = okMsg
        }
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        let reverted = try #require(try await service.showSchedule(id: deferSched.id))
        #expect(reverted.enabled == true)
        #expect(reverted.inFlightFire?.phase == .deferredWaiting)
        #expect(reverted.lastRun == nil)

        // Draft clears 30s later -> retries with fresh fireID and succeeds!
        clk.now = clk.now.addingTimeInterval(30)
        await service.evaluateDueSchedules()
        let succeeded = try #require(try await service.showSchedule(id: deferSched.id))
        #expect(succeeded.inFlightFire == nil)
        #expect(succeeded.lastRun?.outcome == .succeeded)
        #expect(succeeded.enabled == false)

        // Subcase C (Workflow pre-write draft abort): local draft appears AFTER preflight, right before `startWorkflow`
        // -> honors `.deferRetry` with zero Run started, then starts ONCE after draft clears!
        let feature = AgentWorkflowScenario.feature
        let dev = Self.makeInstance(hostID: hostID, workingDirectory: "/work/wf", displayName: "Dev")
        let rev = Self.makeInstance(hostID: hostID, workingDirectory: "/work/wf", displayName: "Rev")
        let wfDraftPhase = LockIsolated(0)
        let wfStarted = LockIsolated(0)
        let wfDir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r7-wf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: wfDir) }
        let wfClock = MutableClock(now: Self.date(2027, 1, 4, 9, 0, 0))
        let wfStore = AgentScheduleStore(fileURL: wfDir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
        let wfService = AgentScheduleService(
            store: wfStore,
            now: { wfClock.now },
            timeZone: { wfClock.timeZone },
            refreshInstances: { [dev, rev] },
            inspectInstance: { $0 },
            checkMessageAvailability: { _, _ in nil },
            hasLocalChatDraft: { _ in
                // Preflight calls hasLocalChatDraft once per bound role (2 calls -> false);
                // then dispatchClaimedWorkflow calls it right before `startWorkflow` (call #3 -> true!),
                // and on retry after draft clears (calls > 3 -> false).
                let count = wfDraftPhase.withValue { val -> Int in
                    val += 1
                    return val
                }
                return count == 3
            },
            sendTrackedMessage: { _, _, _ in },
            lookupMessage: { _ in nil },
            lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [dev, rev], runs: []) },
            startWorkflow: { req in
                wfStarted.withValue { $0 += 1 }
                let def = try feature.builtInDefinition(hostID: hostID)
                return AgentWorkflowRun(
                    id: req.requestID,
                    definition: def,
                    instances: [dev, rev],
                    createdAt: wfClock.now,
                    authorizationExpiresAt: req.authorizationExpiresAt
                )
            }
        )
        let wfSched = try await wfService.createSchedule(.init(
            name: "Workflow Late Draft Defer",
            trigger: .once(at: wfClock.now.addingTimeInterval(60)),
            action: .startWorkflow(
                definitionID: feature.presetID,
                roomID: UUID(),
                roleBindings: [feature.leadRoleID: dev.target, feature.reviewerRoleID: rev.target]
            ),
            busyPolicy: .deferRetry(maxDelayMinutes: 5)
        ))
        wfClock.now = wfClock.now.addingTimeInterval(60)
        await wfService.evaluateDueSchedules()
        #expect(wfStarted.value == 0)
        let wfDeferred = try #require(try await wfService.showSchedule(id: wfSched.id))
        #expect(wfDeferred.enabled == true)
        #expect(wfDeferred.inFlightFire?.phase == .deferredWaiting)

        wfClock.now = wfClock.now.addingTimeInterval(30)
        await wfService.evaluateDueSchedules()
        #expect(wfStarted.value == 1)
        let wfDone = try #require(try await wfService.showSchedule(id: wfSched.id))
        #expect(wfDone.lastRun?.outcome == .succeeded)
        #expect(wfDone.enabled == false)
    }

    // MARK: - R7 / R3 (Round 3): Pre-write busy abort after concurrent reschedule or disable never reverts or fires early

    @Test
    func r7R3PreWriteAbortAfterConcurrentRescheduleOrDisableNeverRevertsOrFiresEarly() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID)
        let agentA = Self.makeInstance(hostID: hostID, conversationID: "conv-a", displayName: "Agent A")
        let agentB = Self.makeInstance(hostID: hostID, conversationID: "conv-b", displayName: "Agent B")
        state.instances = [agentA, agentB]

        let sched = try await service.createSchedule(.init(
            name: "One-Shot A",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agentA.agentID, text: "to A"),
            busyPolicy: .deferRetry(maxDelayMinutes: 10)
        ))

        final class Gate: @unchecked Sendable {
            let lock = NSLock()
            var entered = false
            var enteredCont: CheckedContinuation<Void, Never>?
            var releaseCont: CheckedContinuation<Void, Never>?
        }
        let gate = Gate()
        let sentTargets = LockIsolated<[AgentID]>([])
        state.onSendMessage = { _, inst, _ in
            if inst.agentID == agentA.agentID {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let e = gate.lock.withLock {
                        gate.entered = true
                        gate.releaseCont = cont
                        let c = gate.enteredCont
                        gate.enteredCont = nil
                        return c
                    }
                    e?.resume()
                }
                throw AgentSchedulePreWriteBusyError("Late draft on Agent A")
            }
            sentTargets.withValue { $0.append(inst.agentID) }
        }

        clk.now = clk.now.addingTimeInterval(60)
        let evalTask = Task { await service.evaluateDueSchedules() }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already = gate.lock.withLock {
                if gate.entered { return true }
                gate.enteredCont = cont
                return false
            }
            if already { cont.resume() }
        }

        // While A is `.dispatched`, user edits the schedule to target B tomorrow!
        let dispatched = try #require(try await service.showSchedule(id: sched.id))
        let tomorrow = clk.now.addingTimeInterval(86_400)
        let edited = try await service.updateSchedule(
            id: sched.id,
            expectedRevision: dispatched.revision,
            draft: .init(
                name: "One-Shot B Tomorrow",
                enabled: true,
                trigger: .once(at: tomorrow),
                action: .sendAgentMessage(agentID: agentB.agentID, text: "to B"),
                busyPolicy: .deferRetry(maxDelayMinutes: 10)
            )
        )
        #expect(edited.nextRunAt == tomorrow)

        // Release A's pre-write busy abort.
        let rel = gate.lock.withLock {
            let c = gate.releaseCont
            gate.releaseCont = nil
            return c
        }
        rel?.resume()
        await evalTask.value

        // Schedule MUST NOT revert to `.deferredWaiting`, MUST preserve B & tomorrow, and polling now sends ZERO to B!
        let afterAbort = try #require(try await service.showSchedule(id: sched.id))
        #expect(afterAbort.inFlightFire == nil)
        #expect(afterAbort.enabled == true)
        #expect(afterAbort.nextRunAt == tomorrow)
        #expect(afterAbort.lastRun?.outcome == .skipped)

        clk.now = clk.now.addingTimeInterval(30)
        await service.evaluateDueSchedules()
        #expect(sentTargets.value.isEmpty)

        // Subcase B: User disables schedule while `.dispatched` -> pre-write abort MUST NOT re-enable it!
        let sched2 = try await service.createSchedule(.init(
            name: "One-Shot Disable Race",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agentA.agentID, text: "to A"),
            busyPolicy: .deferRetry(maxDelayMinutes: 10)
        ))
        gate.lock.withLock {
            gate.entered = false
            gate.enteredCont = nil
            gate.releaseCont = nil
        }
        clk.now = clk.now.addingTimeInterval(60)
        let eval2 = Task { await service.evaluateDueSchedules() }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already = gate.lock.withLock {
                if gate.entered { return true }
                gate.enteredCont = cont
                return false
            }
            if already { cont.resume() }
        }
        let disp2 = try #require(try await service.showSchedule(id: sched2.id))
        // Edit schedule to disabled (`setEnabled(false)` when already auto-disabled or `updateSchedule` with `enabled: false`).
        _ = try await service.updateSchedule(
            id: sched2.id,
            expectedRevision: disp2.revision,
            draft: .init(
                name: "Disabled By User",
                enabled: false,
                trigger: .once(at: clk.now.addingTimeInterval(3_600)),
                action: .sendAgentMessage(agentID: agentA.agentID, text: "to A"),
                busyPolicy: .deferRetry(maxDelayMinutes: 10)
            )
        )
        let rel2 = gate.lock.withLock {
            let c = gate.releaseCont
            gate.releaseCont = nil
            return c
        }
        rel2?.resume()
        await eval2.value
        let afterDisableAbort = try #require(try await service.showSchedule(id: sched2.id))
        #expect(afterDisableAbort.enabled == false)
        #expect(afterDisableAbort.inFlightFire == nil)
    }

    // MARK: - R1 (Round 3): Timezone change while in-flight fire is active recomputes `nextRunAt` upon settlement

    @Test
    func r1TimezoneChangeDuringInFlightFireRecomputesNextRunAfterSettlement() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID)
        // 08:00 Asia/Shanghai == 00:00 UTC.
        let shanghai = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let utc = try #require(TimeZone(identifier: "GMT"))
        clk.timeZone = shanghai
        clk.now = Self.date(2027, 1, 4, 8, 0, 0, tzID: "Asia/Shanghai")

        var agent = Self.makeInstance(hostID: hostID, readiness: .busy)
        state.instances = [agent]

        let daily = try await service.createSchedule(.init(
            name: "Daily 09:00",
            trigger: .daily(hour: 9, minute: 0),
            action: .sendAgentMessage(agentID: agent.agentID, text: "morning"),
            busyPolicy: .deferRetry(maxDelayMinutes: 30)
        ))
        let shanghaiNine = Self.date(2027, 1, 4, 9, 0, 0, tzID: "Asia/Shanghai") // 01:00 UTC
        #expect(daily.nextRunAt == shanghaiNine)

        // Manual `runNow` at 08:00 Shanghai enters `.deferredWaiting`.
        let (deferred, _) = try await service.runNow(id: daily.id, expectedRevision: daily.revision)
        #expect(deferred.inFlightFire?.phase == .deferredWaiting)

        // Host switches timezone to GMT/UTC while manual fire is still in flight; polling, listing, AND a
        // routine rename-only `updateSchedule` MUST NOT prematurely stamp GMT without recomputing `nextRunAt`!
        clk.timeZone = utc
        _ = try await service.listSchedules()
        await service.evaluateDueSchedules()
        let beforeRename = try #require(try await service.showSchedule(id: daily.id))
        #expect(beforeRename.inFlightFire?.phase == .deferredWaiting)
        #expect(beforeRename.timeZoneID == shanghai.identifier)

        // R1 (Round 4): Rename-only edit during in-flight wait must preserve old timeZoneID alongside old nextRunAt.
        let renamed = try await service.updateSchedule(
            id: daily.id,
            expectedRevision: beforeRename.revision,
            draft: .init(
                name: "Daily 09:00 Renamed",
                enabled: true,
                trigger: .daily(hour: 9, minute: 0),
                action: .sendAgentMessage(agentID: agent.agentID, text: "morning"),
                busyPolicy: .deferRetry(maxDelayMinutes: 30)
            )
        )
        #expect(renamed.inFlightFire?.phase == .deferredWaiting)
        #expect(renamed.timeZoneID == shanghai.identifier)
        #expect(renamed.nextRunAt == shanghaiNine)

        // Agent becomes ready and manual fire succeeds -> `nextRunAt` immediately recomputes to 09:00 UTC (NOT 01:00 UTC)!
        agent.readiness = .ready
        state.instances = [agent]
        state.onSendMessage = { fireID, inst, text in
            var msg = AgentMessage(id: fireID, instance: inst, text: text, now: clk.now)
            msg.status = .running
            msg.nativeEvent = PluginWorkflowEvent(kind: .submitted, nativeTurnID: "t-tz-done", transcriptPath: "/tmp/tz.jsonl", text: "")
            state.messageLedger[fireID] = msg
        }
        clk.now = clk.now.addingTimeInterval(60) // 00:01 UTC
        await service.evaluateDueSchedules()

        let settled = try #require(try await service.showSchedule(id: daily.id))
        #expect(settled.inFlightFire == nil)
        #expect(settled.lastRun?.outcome == .succeeded)
        #expect(settled.timeZoneID == utc.identifier)
        #expect(settled.nextRunAt == AgentScheduleTrigger.daily(hour: 9, minute: 0).nextFireDate(after: clk.now, in: utc))
        #expect(settled.nextRunAt != shanghaiNine)
    }

    // MARK: - R9-a (Round 2): Server verifies Room membership on save and before execution

    @Test
    func r9aServerRejectsWorkflowBoundAgentOutsideSelectedRoom() async throws {
        let hostID = UUID()
        let roomA = UUID()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r9a-\(UUID().uuidString)")
        let clk = MutableClock(now: Self.date(2027, 1, 4, 9, 0, 0))
        let devInRoomA = Self.makeInstance(hostID: hostID, workingDirectory: "/work/repo", displayName: "Dev A")
        let revInRoomB = Self.makeInstance(hostID: hostID, workingDirectory: "/work/repo", displayName: "Rev B")
        let allowedInRoomA = LockIsolated<Set<AgentID>>([devInRoomA.agentID])

        let store = AgentScheduleStore(fileURL: dir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
        let service = AgentScheduleService(
            store: store,
            now: { clk.now },
            timeZone: { clk.timeZone },
            refreshInstances: { [devInRoomA, revInRoomB] },
            inspectInstance: { $0 },
            checkMessageAvailability: { _, _ in nil },
            sendTrackedMessage: { _, _, _ in },
            lookupMessage: { _ in nil },
            lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [], runs: []) },
            verifyRoomMembership: { roomID, agentIDs, _ in
                guard roomID == roomA else { throw AgentWorkflowError("Unknown Room") }
                for id in agentIDs where !allowedInRoomA.value.contains(id) {
                    throw AgentWorkflowError("All participating Agents must belong to Room A.")
                }
            },
            startWorkflow: { _ in throw AgentScheduleError("should not start") }
        )

        let feature = AgentWorkflowScenario.feature
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.createSchedule(.init(
                name: "Cross-Room Invalid",
                trigger: .once(at: clk.now.addingTimeInterval(60)),
                action: .startWorkflow(
                    definitionID: feature.presetID,
                    roomID: roomA,
                    roleBindings: [
                        feature.leadRoleID: devInRoomA.target,
                        feature.reviewerRoleID: revInRoomB.target,
                    ]
                )
            ))
        }

        // Now add revInRoomB to Room A -> create succeeds; then remove revInRoomB before fire -> pauses for reconfirmation!
        allowedInRoomA.withValue { _ = $0.insert(revInRoomB.agentID) }
        let created = try await service.createSchedule(.init(
            name: "Room A Valid",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .startWorkflow(
                definitionID: feature.presetID,
                roomID: roomA,
                roleBindings: [
                    feature.leadRoleID: devInRoomA.target,
                    feature.reviewerRoleID: revInRoomB.target,
                ]
            )
        ))
        allowedInRoomA.withValue { _ = $0.remove(revInRoomB.agentID) }
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        let paused = try #require(try await service.showSchedule(id: created.id))
        #expect(paused.needsReconfirmation == true)
        #expect(paused.enabled == false)
    }

    // MARK: - R9-a (Round 3): All Auto-create validates Room, remote member removal triggers driftPause, transient unavailability stays busy

    @Test
    func r9aAllAutoCreateValidatesRoomAndRemoteMemberRemovalTriggersDriftPause() async throws {
        let hostID = UUID()
        let remoteHostID = UUID()
        let roomA = UUID()
        let missingRoom = UUID()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r9a-r3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clk = MutableClock(now: Self.date(2027, 1, 4, 9, 0, 0))
        let remoteRev = Self.makeInstance(hostID: remoteHostID, workingDirectory: "/work/repo", displayName: "Remote Rev")
        let localDev = Self.makeInstance(hostID: hostID, workingDirectory: "/work/repo", displayName: "Local Dev")

        enum RoomCheckMode: Sendable {
            case valid(members: Set<AgentID>)
            case roomDeleted
            case transientUnavailable
        }
        let roomMode = LockIsolated<RoomCheckMode>(.valid(members: [localDev.agentID, remoteRev.agentID]))
        let remoteCatalog = LockIsolated<[AgentWorkflowInstance]>([remoteRev])

        let seenRequiresFresh = LockIsolated<[Bool]>([])
        let store = AgentScheduleStore(fileURL: dir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
        let service = AgentScheduleService(
            store: store,
            now: { clk.now },
            timeZone: { clk.timeZone },
            refreshInstances: { [localDev] },
            inspectInstance: { $0 },
            checkMessageAvailability: { _, _ in nil },
            sendTrackedMessage: { _, _, _ in },
            lookupMessage: { _ in nil },
            lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [localDev], runs: []) },
            resolveRoomCatalog: { _ in remoteCatalog.value },
            verifyRoomMembership: { roomID, agentIDs, requiresFresh in
                seenRequiresFresh.withValue { $0.append(requiresFresh) }
                guard roomID == roomA else {
                    throw AgentWorkflowError("This Room no longer exists.")
                }
                switch roomMode.value {
                case let .valid(members):
                    for id in agentIDs where !members.contains(id) {
                        throw AgentWorkflowError("All participating Agents must belong to Room A.")
                    }
                case .roomDeleted:
                    throw AgentWorkflowError("This Room no longer exists.")
                case .transientUnavailable:
                    throw AgentScheduleError("This Room could not be verified right now.", code: "room_unavailable")
                }
            },
            startWorkflow: { _ in throw AgentScheduleError("should not start") }
        )

        let feature = AgentWorkflowScenario.feature
        let autoSpec = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/repo")

        // 1. All-Auto-create with nonexistent Room MUST be rejected on save!
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.createSchedule(.init(
                name: "All Auto Bad Room",
                trigger: .once(at: clk.now.addingTimeInterval(60)),
                action: .startWorkflow(
                    definitionID: feature.presetID,
                    roomID: missingRoom,
                    roleLaunchSpecs: [feature.leadRoleID: autoSpec, feature.reviewerRoleID: autoSpec]
                )
            ))
        }

        // 2. All-Auto-create with valid Room succeeds; when Room is later deleted, preflight pauses for reconfirmation!
        let allAuto = try await service.createSchedule(.init(
            name: "All Auto Good Room",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .startWorkflow(
                definitionID: feature.presetID,
                roomID: roomA,
                roleLaunchSpecs: [feature.leadRoleID: autoSpec, feature.reviewerRoleID: autoSpec]
            ),
            busyPolicy: .deferRetry(maxDelayMinutes: 5)
        ))
        // Transient Room unavailability stays `.deferredWaiting` (busy), NOT driftPause!
        roomMode.setValue(.transientUnavailable)
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        let duringOutage = try #require(try await service.showSchedule(id: allAuto.id))
        #expect(duringOutage.needsReconfirmation == false)
        #expect(duringOutage.inFlightFire?.phase == .deferredWaiting)

        // Confirmed Room deletion -> `.driftPause` (`needsReconfirmation == true, enabled == false`)!
        roomMode.setValue(.roomDeleted)
        clk.now = clk.now.addingTimeInterval(30)
        await service.evaluateDueSchedules()
        let afterDelete = try #require(try await service.showSchedule(id: allAuto.id))
        #expect(afterDelete.needsReconfirmation == true)
        #expect(afterDelete.enabled == false)

        // 3. Remote bound member removed from Room (Room catalog filters it out -> `[]`):
        // preflight runs `verifyRoomMembership` BEFORE `resolveRoomCatalog` so it pauses instead of deferring as `.busy`!
        roomMode.setValue(.valid(members: [localDev.agentID, remoteRev.agentID]))
        let crossHost = try await service.createSchedule(.init(
            name: "Cross-Host Room Member",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .startWorkflow(
                definitionID: feature.presetID,
                roomID: roomA,
                roleBindings: [feature.leadRoleID: localDev.target, feature.reviewerRoleID: remoteRev.target]
            ),
            busyPolicy: .deferRetry(maxDelayMinutes: 10)
        ))
        roomMode.setValue(.valid(members: [localDev.agentID]))
        remoteCatalog.setValue([])
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        let afterRemoval = try #require(try await service.showSchedule(id: crossHost.id))
        #expect(afterRemoval.needsReconfirmation == true)
        #expect(afterRemoval.enabled == false)
        // Cross-host workflow MUST request fresh authoritative Room verification (`requiresFresh == true`),
        // whereas pure local all-Auto-create used `requiresFresh == false`.
        #expect(seenRequiresFresh.value.contains(false))
        #expect(seenRequiresFresh.value.contains(true))

        // 4. R9-a (Round 5): Auto-create `.fork` with `.agent(forkSource.target)` MUST include `forkSource` in Room membership checks!
        let forkSource = Self.makeInstance(hostID: hostID, workingDirectory: "/work/repo", displayName: "Fork Source")
        let forkSpec = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            destination: .followBoundRole,
            workingDirectory: "/work/repo",
            mode: .fork,
            forkSource: .agent(forkSource.target)
        )
        // Reject on save if `forkSource` is NOT in Room A.
        roomMode.setValue(.valid(members: [localDev.agentID]))
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.createSchedule(.init(
                name: "Fork Source Outside Room",
                trigger: .once(at: clk.now.addingTimeInterval(60)),
                action: .startWorkflow(
                    definitionID: feature.presetID,
                    roomID: roomA,
                    roleBindings: [feature.leadRoleID: localDev.target],
                    roleLaunchSpecs: [feature.reviewerRoleID: forkSpec]
                )
            ))
        }
        // Create while `forkSource` is in Room A, then remove `forkSource` from Room A before fire -> `.driftPause`!
        roomMode.setValue(.valid(members: [localDev.agentID, forkSource.agentID]))
        let forkSched = try await service.createSchedule(.init(
            name: "Fork Source Member",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .startWorkflow(
                definitionID: feature.presetID,
                roomID: roomA,
                roleBindings: [feature.leadRoleID: localDev.target],
                roleLaunchSpecs: [feature.reviewerRoleID: forkSpec]
            ),
            busyPolicy: .deferRetry(maxDelayMinutes: 5)
        ))
        roomMode.setValue(.valid(members: [localDev.agentID]))
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        let forkPaused = try #require(try await service.showSchedule(id: forkSched.id))
        #expect(forkPaused.needsReconfirmation == true)
        #expect(forkPaused.enabled == false)
    }

    // MARK: - R11-b (Round 4 & 5): Post-claim async draft/directory check advancing clock past deadline skips with zero Workflow start

    @Test
    func r11bWorkflowClaimedDraftCheckAdvancingClockPastDeadlineSkipsWithZeroStart() async throws {
        let hostID = UUID()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r11b-wf-r4-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clk = MutableClock(now: Self.date(2027, 1, 4, 9, 0, 0))
        let devState = LockIsolated(Self.makeInstance(hostID: hostID, workingDirectory: "/work/wf", displayName: "Dev", readiness: .busy))
        let rev = Self.makeInstance(hostID: hostID, workingDirectory: "/work/wf", displayName: "Rev", readiness: .ready)
        let wfStarted = LockIsolated(0)
        let postClaimDraftCheckHit = LockIsolated(false)
        let targetSchedID = LockIsolated<UUID?>(nil)
        let feature = AgentWorkflowScenario.feature

        let store = AgentScheduleStore(fileURL: dir.appendingPathComponent("Schedules/schedules.json"), hostID: hostID)
        let service = AgentScheduleService(
            store: store,
            now: { clk.now },
            timeZone: { clk.timeZone },
            refreshInstances: { [devState.value, rev] },
            inspectInstance: { $0 },
            checkMessageAvailability: { _, _ in nil },
            hasLocalChatDraft: { _ in
                // R11-b (Round 5): Only advance the clock AFTER `claimFire` has genuinely persisted `.dispatched`
                // on disk so we provably exercise `dispatchClaimedWorkflow`'s post-claim deadline guard!
                if let id = targetSchedID.value,
                   (try? await store.schedule(id: id)?.inFlightFire?.phase) == .dispatched,
                   !postClaimDraftCheckHit.value {
                    postClaimDraftCheckHit.setValue(true)
                    clk.now = clk.now.addingTimeInterval(2)
                }
                return false
            },
            sendTrackedMessage: { _, _, _ in },
            lookupMessage: { _ in nil },
            lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [devState.value, rev], runs: []) },
            startWorkflow: { req in
                wfStarted.withValue { $0 += 1 }
                let def = try feature.builtInDefinition(hostID: hostID)
                return AgentWorkflowRun(
                    id: req.requestID,
                    definition: def,
                    instances: [devState.value, rev],
                    createdAt: clk.now,
                    authorizationExpiresAt: req.authorizationExpiresAt
                )
            }
        )

        let sched = try await service.createSchedule(.init(
            name: "WF Post-Claim Deadline Race",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .startWorkflow(
                definitionID: feature.presetID,
                roomID: UUID(),
                roleBindings: [feature.leadRoleID: devState.value.target, feature.reviewerRoleID: rev.target]
            ),
            busyPolicy: .deferRetry(maxDelayMinutes: 5)
        ))
        targetSchedID.setValue(sched.id)

        // Due at T+60 while Dev is busy -> enters `.deferredWaiting` (deadline T+360).
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        #expect(try await service.showSchedule(id: sched.id)?.inFlightFire?.phase == .deferredWaiting)
        #expect(postClaimDraftCheckHit.value == false)

        // At T+359 (299s), Dev becomes ready -> claim persists `.dispatched` at 299s, then post-claim draft check
        // observes `.dispatched` and pushes clock to 301s -> `dispatchClaimedWorkflow` aborts with zero start!
        devState.withValue { $0.readiness = .ready }
        clk.now = clk.now.addingTimeInterval(299)
        await service.evaluateDueSchedules()

        #expect(postClaimDraftCheckHit.value == true)
        #expect(wfStarted.value == 0)
        let settled = try #require(try await service.showSchedule(id: sched.id))
        #expect(settled.inFlightFire == nil)
        #expect(settled.lastRun?.outcome == .skipped)
    }

    // MARK: - R11-b (Round 3): Defer deadline expiring during claimFire lock wait or persistData skips with zero dispatch

    @Test
    func r11bDeferExpiringDuringClaimFirePersistenceSkipsWithZeroDispatch() async throws {
        let hostID = UUID()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r11b-r3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clk = MutableClock(now: Self.date(2027, 1, 4, 9, 0, 0))
        let agentState = LockIsolated(Self.makeInstance(hostID: hostID, readiness: .busy))
        let sentCount = LockIsolated(0)

        final class PersistGate: @unchecked Sendable {
            let lock = NSLock()
            var suspendNext = false
            var entered = false
            var enteredCont: CheckedContinuation<Void, Never>?
            var releaseCont: CheckedContinuation<Void, Never>?
        }
        let gate = PersistGate()
        let store = AgentScheduleStore(
            fileURL: dir.appendingPathComponent("Schedules/schedules.json"),
            hostID: hostID,
            persistData: { data, dest in
                let shouldWait = gate.lock.withLock {
                    if gate.suspendNext {
                        gate.suspendNext = false
                        return true
                    }
                    return false
                }
                if shouldWait {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let e = gate.lock.withLock {
                            gate.entered = true
                            gate.releaseCont = cont
                            let c = gate.enteredCont
                            gate.enteredCont = nil
                            return c
                        }
                        e?.resume()
                    }
                }
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: dest, options: .atomic)
            }
        )
        let service = AgentScheduleService(
            store: store,
            now: { clk.now },
            timeZone: { clk.timeZone },
            refreshInstances: { [agentState.value] },
            inspectInstance: { $0 },
            checkMessageAvailability: { _, _ in nil },
            sendTrackedMessage: { _, _, _ in sentCount.withValue { $0 += 1 } },
            lookupMessage: { _ in nil },
            lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [], runs: []) },
            startWorkflow: { _ in throw AgentScheduleError("unused") }
        )

        let sched = try await service.createSchedule(.init(
            name: "ClaimFire Deadline Race",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agentState.value.agentID, text: "late"),
            busyPolicy: .deferRetry(maxDelayMinutes: 5)
        ))

        // Due at T+60 -> enters `.deferredWaiting` (deadline T+360).
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        #expect(try await service.showSchedule(id: sched.id)?.inFlightFire?.phase == .deferredWaiting)

        // At T+359 (299s elapsed), Agent is ready; preflight finishes at 299s, then `claimFire` suspends in `persistData`!
        agentState.withValue { $0.readiness = .ready }
        clk.now = clk.now.addingTimeInterval(299)
        gate.lock.withLock { gate.suspendNext = true }
        let evalTask = Task { await service.evaluateDueSchedules() }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already = gate.lock.withLock {
                if gate.entered { return true }
                gate.enteredCont = cont
                return false
            }
            if already { cont.resume() }
        }

        // Clock advances past 5m deadline (T+361, 301s elapsed) BEFORE `claimFire` returns!
        clk.now = clk.now.addingTimeInterval(2)
        let rel = gate.lock.withLock {
            let c = gate.releaseCont
            gate.releaseCont = nil
            return c
        }
        rel?.resume()
        await evalTask.value

        // MUST settle `.skipped` with ZERO message dispatched!
        #expect(sentCount.value == 0)
        let after = try #require(try await service.showSchedule(id: sched.id))
        #expect(after.inFlightFire == nil)
        #expect(after.lastRun?.outcome == .skipped)
    }

    // MARK: - R11-b (Round 2): Defer deadline re-checked AFTER async preflight completes

    @Test
    func r11bDeferExpiringDuringAsyncPreflightSkipsWithZeroDispatch() async throws {
        let hostID = UUID()
        let (_, service, state, clk, _) = Self.makeHarness(hostID: hostID)
        var agent = Self.makeInstance(hostID: hostID, readiness: .busy)
        state.instances = [agent]

        let sched = try await service.createSchedule(.init(
            name: "Deadline Race",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .sendAgentMessage(agentID: agent.agentID, text: "late"),
            busyPolicy: .deferRetry(maxDelayMinutes: 5)
        ))

        // Due at T+60 -> enters deferredWaiting with deadline T+360 (5m).
        clk.now = clk.now.addingTimeInterval(60)
        await service.evaluateDueSchedules()
        #expect(try await service.showSchedule(id: sched.id)?.inFlightFire?.phase == .deferredWaiting)

        // At T+359 (299s elapsed, 1s before deadline), Agent becomes ready, but async `inspectInstance` takes 6s -> T+365 (>= deadline)!
        agent.readiness = .ready
        state.instances = [agent]
        state.inspectedOverride = { inst in
            clk.now = clk.now.addingTimeInterval(6)
            return inst
        }
        clk.now = clk.now.addingTimeInterval(299)
        await service.evaluateDueSchedules()

        // MUST NOT dispatch after deadline; settles `.skipped` cleanly!
        #expect(state.sentMessages.isEmpty)
        let after = try #require(try await service.showSchedule(id: sched.id))
        #expect(after.inFlightFire == nil)
        #expect(after.lastRun?.outcome == .skipped)
    }

    // MARK: - R13 (Round 2): Startup reconciliation barrier coalesces concurrent calls & pins startup fireID

    @Test
    func r13StartupReconciliationBarrierPreventsPrematureUncertainOnOtherSchedules() async throws {
        let hostID = UUID()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-r13-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("Schedules/schedules.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let t0 = Self.date(2027, 1, 4, 9, 0, 0)
        let clk = MutableClock(now: t0.addingTimeInterval(60))
        let agent = Self.makeInstance(hostID: hostID, readiness: .ready)
        let msgAction = AgentScheduleAction.sendAgentMessage(.init(
            agentID: agent.agentID,
            displayName: agent.displayName,
            expectedPluginID: agent.pluginID,
            expectedConversationID: agent.conversationID,
            expectedWorkingDirectory: agent.workingDirectory,
            text: "msg"
        ))

        let fireA = UUID()
        let fireB = UUID()
        let seedStore = AgentScheduleStore(fileURL: url, hostID: hostID)
        let schedA = try await seedStore.insert(AgentSchedule(
            hostID: hostID,
            name: "Pre-Restart A",
            trigger: .interval(minutes: 15, anchor: t0),
            timeZoneID: "Asia/Shanghai",
            action: msgAction,
            nextRunAt: t0.addingTimeInterval(900),
            inFlightFire: AgentScheduleInFlightFire(
                fireID: fireA,
                triggerKind: .scheduled,
                scheduledFor: t0,
                claimedAt: t0,
                dispatchedAt: t0,
                phase: .dispatched,
                dispatchedAction: msgAction
            ),
            createdAt: t0,
            updatedAt: t0
        ))
        let schedB = try await seedStore.insert(AgentSchedule(
            hostID: hostID,
            name: "Pre-Restart Deferred B",
            trigger: .interval(minutes: 15, anchor: t0),
            timeZoneID: "Asia/Shanghai",
            action: msgAction,
            busyPolicy: .deferRetry(maxDelayMinutes: 10),
            nextRunAt: t0.addingTimeInterval(900),
            inFlightFire: AgentScheduleInFlightFire(
                fireID: fireB,
                triggerKind: .scheduled,
                scheduledFor: t0,
                claimedAt: t0,
                dispatchedAt: nil,
                phase: .deferredWaiting,
                deferDeadline: t0.addingTimeInterval(600)
            ),
            createdAt: t0,
            updatedAt: t0
        ))

        final class BarrierBox: @unchecked Sendable {
            let lock = NSLock()
            var enteredA = false
            var enteredCont: CheckedContinuation<Void, Never>?
            var releaseCont: CheckedContinuation<Void, Never>?
            var ledger: [UUID: AgentMessage] = [:]
            var sentIDs: [UUID] = []
        }
        let box = BarrierBox()

        let restartedStore = AgentScheduleStore(fileURL: url, hostID: hostID)
        let service = AgentScheduleService(
            store: restartedStore,
            now: { clk.now },
            timeZone: { clk.timeZone },
            acceptanceTimeoutSeconds: 35,
            refreshInstances: { [agent] },
            inspectInstance: { $0 },
            checkMessageAvailability: { _, _ in nil },
            sendTrackedMessage: { fireID, inst, text in
                box.lock.withLock {
                    box.sentIDs.append(fireID)
                    var msg = AgentMessage(id: fireID, instance: inst, text: text, now: clk.now)
                    msg.status = .awaitingAcceptance
                    box.ledger[fireID] = msg
                }
            },
            lookupMessage: { id in
                if id == fireA {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let e = box.lock.withLock {
                            box.enteredA = true
                            box.releaseCont = cont
                            let c = box.enteredCont
                            box.enteredCont = nil
                            return c
                        }
                        e?.resume()
                    }
                    return nil
                }
                return box.lock.withLock { box.ledger[id] }
            },
            lookupWorkflowArchive: { AgentWorkflowArchive(hostID: hostID, definitions: [], instances: [], runs: []) },
            startWorkflow: { _ in throw AgentScheduleError("unused") }
        )

        // Start first evaluation (begins startup reconciliation on A and suspends inside lookupMessage(fireA)).
        let eval1 = Task { await service.evaluateDueSchedules() }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already = box.lock.withLock {
                if box.enteredA { return true }
                box.enteredCont = cont
                return false
            }
            if already { cont.resume() }
        }

        // Launch concurrent second evaluation while A's startup recovery is STILL suspended.
        let eval2 = Task { await service.evaluateDueSchedules() }
        try await Task.sleep(for: .milliseconds(30))

        // B MUST NOT have been dispatched while startup recovery for A is still in progress!
        #expect(box.lock.withLock { box.sentIDs.isEmpty })

        // Release A's startup recovery!
        let rel = box.lock.withLock {
            let c = box.releaseCont
            box.releaseCont = nil
            return c
        }
        rel?.resume()
        await eval1.value
        await eval2.value

        // A settled `.uncertain` (pre-restart unconfirmed), while B transitioned normally to `.dispatched`
        // awaiting normal acceptance (NOT prematurely marked `.uncertain` by startup recovery!).
        let finalA = try #require(try await service.showSchedule(id: schedA.id))
        let finalB = try #require(try await service.showSchedule(id: schedB.id))
        #expect(finalA.lastRun?.outcome == .uncertain)
        #expect(finalB.inFlightFire?.phase == .dispatched)
        #expect(finalB.lastRun == nil)
    }

    // MARK: - F4 (TC44): Nested attachments and unknown fields rejected inside role_launch_specs & role_bindings

    @Test
    func f4NestedAttachmentAndUnknownFieldsRejectedAcrossRoleLaunchSpecsAndBindings() throws {
        let now = Self.date(2027, 1, 5, 9, 0)
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let feature = AgentWorkflowScenario.feature
        let roomID = UUID()
        let hostID = UUID()
        let validTarget: JSONValue = .object([
            "hostID": .string(hostID.uuidString),
            "windowID": .string(UUID().uuidString),
            "paneID": .string(UUID().uuidString),
        ])

        let attachmentVariants: [(String, JSONValue)] = [
            ("attachmentIDs", .array([.string(UUID().uuidString)])),
            ("attachment_ids", .array([.string(UUID().uuidString)])),
            ("attachments", .array([.string("/tmp/secret.png")])),
            ("additionalAttachmentIDs", .array([.string(UUID().uuidString)])),
            ("additional_attachment_ids", .array([.string(UUID().uuidString)])),
        ]

        // 1. Create rejects all attachment field variants nested inside role_launch_specs.
        for (key, value) in attachmentVariants {
            let params: [String: JSONValue] = [
                "name": .string("Nested attachment create \(key)"),
                "action_type": .string("workflow"),
                "definition_id": .string(feature.presetID.uuidString),
                "room_id": .string(roomID.uuidString),
                "every": .string("15m"),
                "role_launch_specs": .object([
                    feature.leadRoleID.uuidString: .object([
                        "pluginID": .string("codex"),
                        "destination": .string("newRoom"),
                        "workingDirectory": .string("/tmp/project"),
                        key: value,
                    ]),
                ]),
            ]
            do {
                _ = try AgentScheduleRPCCodec.parseCreateDraft(params, now: now, timeZone: tz)
                Issue.record("Expected attachments_unsupported for role_launch_specs.\(key)")
            } catch let error as AgentScheduleError {
                #expect(error.code == "attachments_unsupported")
            }
        }

        // 2. Nested attachment inside role_bindings and deeply nested inside modelSelection are also rejected.
        let nestedBindingAttachment: [String: JSONValue] = [
            "name": .string("Binding attachment"),
            "action_type": .string("workflow"),
            "definition_id": .string(feature.presetID.uuidString),
            "room_id": .string(roomID.uuidString),
            "every": .string("15m"),
            "role_bindings": .object([
                feature.leadRoleID.uuidString: .object([
                    "hostID": .string(hostID.uuidString),
                    "windowID": .string(UUID().uuidString),
                    "paneID": .string(UUID().uuidString),
                    "attachments": .array([.string("a.png")]),
                ]),
            ]),
        ]
        do {
            _ = try AgentScheduleRPCCodec.parseCreateDraft(nestedBindingAttachment, now: now, timeZone: tz)
            Issue.record("Expected attachments_unsupported for role_bindings.attachments")
        } catch let error as AgentScheduleError {
            #expect(error.code == "attachments_unsupported")
        }

        let deeplyNestedAttachment: [String: JSONValue] = [
            "name": .string("Deep nested attachment"),
            "action_type": .string("workflow"),
            "definition_id": .string(feature.presetID.uuidString),
            "room_id": .string(roomID.uuidString),
            "every": .string("15m"),
            "role_launch_specs": .object([
                feature.leadRoleID.uuidString: .object([
                    "pluginID": .string("codex"),
                    "destination": .string("followBoundRole"),
                    "modelSelection": .object([
                        "model": .string("gpt-5.4"),
                        "attachmentIDs": .array([.string(UUID().uuidString)]),
                    ]),
                ]),
            ]),
        ]
        do {
            _ = try AgentScheduleRPCCodec.parseCreateDraft(deeplyNestedAttachment, now: now, timeZone: tz)
            Issue.record("Expected attachments_unsupported for deeply nested attachmentIDs")
        } catch let error as AgentScheduleError {
            #expect(error.code == "attachments_unsupported")
        }

        // 3. Unknown non-attachment keys inside role_launch_specs and role_bindings are rejected (never silently dropped).
        let unknownLaunchKey: [String: JSONValue] = [
            "name": .string("Unknown spec key"),
            "action_type": .string("workflow"),
            "definition_id": .string(feature.presetID.uuidString),
            "room_id": .string(roomID.uuidString),
            "every": .string("15m"),
            "role_launch_specs": .object([
                feature.leadRoleID.uuidString: .object([
                    "pluginID": .string("codex"),
                    "destination": .string("followBoundRole"),
                    "unexpectedField": .string("ignored-before"),
                ]),
            ]),
        ]
        do {
            _ = try AgentScheduleRPCCodec.parseCreateDraft(unknownLaunchKey, now: now, timeZone: tz)
            Issue.record("Expected invalid_params for unknown role_launch_specs key")
        } catch let error as AgentScheduleError {
            #expect(error.code == "invalid_params")
        }

        let unknownBindingKey: [String: JSONValue] = [
            "name": .string("Unknown binding key"),
            "action_type": .string("workflow"),
            "definition_id": .string(feature.presetID.uuidString),
            "room_id": .string(roomID.uuidString),
            "every": .string("15m"),
            "role_bindings": .object([
                feature.leadRoleID.uuidString: .object([
                    "hostID": .string(hostID.uuidString),
                    "windowID": .string(UUID().uuidString),
                    "paneID": .string(UUID().uuidString),
                    "extraField": .bool(true),
                ]),
            ]),
        ]
        do {
            _ = try AgentScheduleRPCCodec.parseCreateDraft(unknownBindingKey, now: now, timeZone: tz)
            Issue.record("Expected invalid_params for unknown role_bindings key")
        } catch let error as AgentScheduleError {
            #expect(error.code == "invalid_params")
        }

        // 4. Preserved path: valid role_launch_specs and role_bindings parse cleanly on create and update,
        //    while update also rejects nested attachments.
        let validCreateParams: [String: JSONValue] = [
            "name": .string("Valid role workflow"),
            "action_type": .string("workflow"),
            "definition_id": .string(feature.presetID.uuidString),
            "room_id": .string(roomID.uuidString),
            "every": .string("15m"),
            "role_bindings": .object([
                feature.leadRoleID.uuidString: validTarget,
            ]),
            "role_launch_specs": .object([
                feature.reviewerRoleID.uuidString: .object([
                    "pluginID": .string("codex"),
                    "destination": .string("followBoundRole"),
                    "workingDirectory": .string("/tmp/project"),
                    "modelSelection": .object(["model": .string("gpt-5.4"), "effort": .string("high")]),
                    "autoRecycle": .bool(true),
                ]),
            ]),
        ]
        let created = try AgentScheduleRPCCodec.parseCreateDraft(validCreateParams, now: now, timeZone: tz)
        guard case let .startWorkflow(_, _, _, _, bindings, specs, _, _, _, _) = created.action else {
            Issue.record("Expected workflow action draft")
            return
        }
        #expect(bindings[feature.leadRoleID]?.hostID == hostID)
        #expect(specs[feature.reviewerRoleID]?.pluginID == "codex")
        #expect(specs[feature.reviewerRoleID]?.autoRecycle == true)

        let existingSchedule = AgentSchedule(
            hostID: hostID,
            name: "Valid role workflow",
            trigger: .interval(minutes: 15, anchor: now),
            timeZoneID: tz.identifier,
            action: .startWorkflow(AgentScheduleWorkflowAction(
                definitionID: feature.presetID,
                definitionName: "Feature",
                expectedRevision: AgentWorkflowScenario.currentVersion,
                roomID: roomID,
                roleBindings: bindings,
                roleLaunchSpecs: specs
            )),
            nextRunAt: now.addingTimeInterval(900),
            createdAt: now,
            updatedAt: now
        )
        let badUpdateParams: [String: JSONValue] = [
            "id": .string(existingSchedule.id.uuidString),
            "revision": .int(existingSchedule.revision),
            "role_launch_specs": .object([
                feature.reviewerRoleID.uuidString: .object([
                    "pluginID": .string("codex"),
                    "destination": .string("followBoundRole"),
                    "attachment_ids": .array([.string(UUID().uuidString)]),
                ]),
            ]),
        ]
        do {
            _ = try AgentScheduleRPCCodec.parseUpdateDraft(badUpdateParams, merging: existingSchedule, now: now, timeZone: tz)
            Issue.record("Expected attachments_unsupported on update")
        } catch let error as AgentScheduleError {
            #expect(error.code == "attachments_unsupported")
        }
    }

    // MARK: - F9 (TC37 / TC39): Terminal / deleted Runs clear activeRunID across hook, startup, read & settlement race

    @Test
    func f9ActiveRunIDClearsOnEndDeleteCompletionStartupAndSettlementRaceWhilePreservingActiveRuns() async throws {
        let hostID = UUID()
        let roomID = UUID()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-sched-f9-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("Schedules/schedules.json")
        let clk = MutableClock(now: Self.date(2027, 1, 5, 9, 0, 0))
        let (_, service, state, _, _) = Self.makeHarness(hostID: hostID, fileURL: fileURL, clock: clk)

        let def = Self.makeCustomDefinition(hostID: hostID, revision: 1, autoCreateDir: "/work/f9")
        state.workflowArchive.definitions.append(def)

        func createWFSchedule(name: String) async throws -> AgentSchedule {
            try await service.createSchedule(.init(
                name: name,
                trigger: .interval(minutes: 10, anchor: clk.now),
                action: .startWorkflow(definitionID: def.id, roomID: roomID, initialInputText: name),
                busyPolicy: .skip
            ))
        }

        // 1. Start two periodic workflow schedules and verify both record activeRunID.
        let schedA = try await createWFSchedule(name: "F9-A")
        let schedB = try await createWFSchedule(name: "F9-B")
        clk.now = clk.now.addingTimeInterval(600)
        await service.evaluateDueSchedules()

        let activeA = try #require(try await service.showSchedule(id: schedA.id))
        let activeB = try #require(try await service.showSchedule(id: schedB.id))
        let runAID = try #require(activeA.activeRunID)
        let runBID = try #require(activeB.activeRunID)
        #expect(runAID != runBID)

        // 2. Preserved path: non-terminal (.running, .paused, .finishing) Runs retain activeRunID across show/list/poll
        //    and continue enforcing TC23 overlap protection.
        let runAIndex = try #require(state.workflowArchive.runs.firstIndex(where: { $0.id == runAID }))
        let runBIndex = try #require(state.workflowArchive.runs.firstIndex(where: { $0.id == runBID }))
        state.workflowArchive.runs[runBIndex].status = .paused
        #expect(try await service.showSchedule(id: schedB.id)?.activeRunID == runBID)
        #expect(try await service.listSchedules().first(where: { $0.id == schedB.id })?.activeRunID == runBID)
        let startedBeforeOverlap = state.startedWorkflows.count
        clk.now = clk.now.addingTimeInterval(600)
        await service.evaluateDueSchedules()
        #expect(state.startedWorkflows.count == startedBeforeOverlap)
        #expect(try await service.showSchedule(id: schedA.id)?.activeRunID == runAID)
        #expect(try await service.showSchedule(id: schedB.id)?.activeRunID == runBID)

        // 3. Direct hook `handleWorkflowRunEnded` clears matching schedule A while preserving unrelated active B.
        state.workflowArchive.runs[runAIndex].status = .ended
        await service.handleWorkflowRunEnded(runID: runAID)
        #expect(try await service.store.schedule(id: schedA.id)?.activeRunID == nil)
        #expect(try await service.store.schedule(id: schedB.id)?.activeRunID == runBID)

        // 4. Missed hook (e.g., async completion or deleted Run): `showSchedule` / `listSchedules` self-heal stale activeRunID.
        state.workflowArchive.runs.removeAll { $0.id == runBID }
        #expect(try await service.showSchedule(id: schedB.id)?.activeRunID == nil)
        #expect(try await service.store.schedule(id: schedB.id)?.activeRunID == nil)

        // 5. After clearing, next trigger starts fresh Run C for schedA, then Host restarts with Run C already `.ended`
        //    on disk -> startup reconciliation clears stale activeRunID automatically without waiting for next due time!
        clk.now = clk.now.addingTimeInterval(600)
        await service.evaluateDueSchedules()
        let activeA2 = try #require(try await service.showSchedule(id: schedA.id))
        let runCID = try #require(activeA2.activeRunID)
        #expect(runCID != runAID)

        let runCIndex = try #require(state.workflowArchive.runs.firstIndex(where: { $0.id == runCID }))
        state.workflowArchive.runs[runCIndex].status = .ended
        let (_, restartedService, restartedState, _, _) = Self.makeHarness(hostID: hostID, fileURL: fileURL, clock: clk)
        restartedState.workflowArchive = state.workflowArchive
        await restartedService.markHostStartupReady()
        #expect(try await restartedService.store.schedule(id: schedA.id)?.activeRunID == nil)

        // 6. Settlement race & catch recovery: if Run is already terminal before `settleFire` finishes,
        //    neither normal `executeWorkflow` nor `catch` recovery leaves a stale activeRunID.
        let raceSched = try await restartedService.createSchedule(.init(
            name: "F9-Race",
            trigger: .once(at: clk.now.addingTimeInterval(60)),
            action: .startWorkflow(definitionID: def.id, roomID: roomID, initialInputText: "race")
        ))
        restartedState.onStartWorkflow = { req in
            var run = AgentWorkflowRun(
                id: req.requestID,
                definition: def,
                instances: [],
                createdAt: clk.now,
                authorizationExpiresAt: req.authorizationExpiresAt
            )
            run.status = .ended
            restartedState.workflowArchive.runs.append(run)
            throw AgentScheduleError("simulated post-create transport failure")
        }
        clk.now = clk.now.addingTimeInterval(60)
        await restartedService.evaluateDueSchedules()
        let settledRace = try #require(try await restartedService.store.schedule(id: raceSched.id))
        #expect(settledRace.lastRun?.outcome == .succeeded)
        #expect(settledRace.activeRunID == nil)
    }
}

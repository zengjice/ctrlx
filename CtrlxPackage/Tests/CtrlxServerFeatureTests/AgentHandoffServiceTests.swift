import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

private actor TestMessageBox {
    var messages: [UUID: AgentMessage] = [:]
    var sendAttempts = 0
    var worktreeCreated = false
    var targetReady = false

    func store(_ message: AgentMessage) {
        messages[message.id] = message
    }

    func update(_ id: UUID, _ mutate: @Sendable (inout AgentMessage) -> Void) {
        guard var msg = messages[id] else { return }
        mutate(&msg)
        messages[id] = msg
    }

    func message(_ id: UUID) -> AgentMessage? {
        messages[id]
    }

    func recordSendAttempt() {
        sendAttempts += 1
    }

    func markWorktreeCreated() {
        worktreeCreated = true
    }

    func setTargetReady(_ ready: Bool) {
        targetReady = ready
    }
}

private actor AsyncBarrier {
    private var arrived = false
    private var released = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        arrived = true
        let waiters = arrivalWaiters
        arrivalWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        if released {
            return
        }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilArrived() async {
        if arrived {
            return
        }
        await withCheckedContinuation { continuation in
            arrivalWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

private actor FakeHandoffCore: AgentContextExporting, AgentWorkflowProviding {
    let pluginID: String
    let launchCommand: LaunchCommand?
    let maxInputBytes: Int
    var items: [AgentHandoffItem]
    var preCompactionUserDigests: [AgentHandoffUserDigest] = []
    var exportError: (any Error)?

    init(
        pluginID: String,
        items: [AgentHandoffItem] = [],
        maxInputBytes: Int = 256 * 1_024,
        launchCommand: LaunchCommand? = nil
    ) {
        self.pluginID = pluginID
        self.items = items
        self.maxInputBytes = maxInputBytes
        self.launchCommand = launchCommand ?? LaunchCommand(command: pluginID, args: [])
    }

    func setItems(_ items: [AgentHandoffItem], preCompactionUserDigests: [AgentHandoffUserDigest] = []) {
        self.items = items
        self.preCompactionUserDigests = preCompactionUserDigests
    }

    func exportHandoffHistory(
        sessionID: String,
        projectPath _: String,
        invocation _: AgentResumeInvocation?,
        afterCursor _: String?
    ) async throws -> AgentHandoffExport {
        if let exportError {
            throw exportError
        }
        return AgentHandoffExport(
            pluginID: pluginID,
            conversationID: sessionID,
            items: items,
            evidence: AgentHandoffFileEvidence(path: "/tmp/\(sessionID).jsonl", byteCount: 256, modifiedAt: Date(), contentSHA256: "sha-\(sessionID)"),
            omittedAtSource: 0,
            preCompactionUserDigests: preCompactionUserDigests
        )
    }

    nonisolated var workflowCapabilities: AgentWorkflowCapabilities {
        .init(maximumInputBytes: maxInputBytes, mediaTypes: [])
    }

    nonisolated var workflowComposer: AgentWorkflowComposer {
        .init(prompt: "> ")
    }

    nonisolated func workflowTranscript(conversationID _: String, nativeTurnID _: String, prompt _: String, candidate _: String) -> any AgentWorkflowTranscriptParser {
        fatalError("Not used in handoff unit tests")
    }

    func commandForLaunch(projectPath _: String) async -> LaunchCommand? {
        launchCommand
    }

    func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
    func handleIngress(_: IngressFrame) async -> PluginEvent? {
        nil
    }

    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
    func refreshProjects() async { }
    func install(configRoot _: String?) async throws -> InstallResult {
        .alreadyInstalled
    }

    func uninstall(configRoot _: String?) async throws { }
    func installStatus(configRoot _: String?) async -> PluginInstallStatus {
        .installed(version: "1")
    }

    func applySettings(_: Data) async -> SettingsResult {
        .applied
    }

    func shutdown() async { }
}

@MainActor
struct AgentHandoffServiceTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-handoff-service-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSource(
        paneID: String = "%1",
        pluginID: String = "codex",
        sessionID: String = UUID().uuidString,
        workspacePane: WorkspacePaneIdentity = .init(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
    ) throws -> AgentForkSource {
        try #require(AgentForkSource(pane: PaneState(
            paneId: paneID,
            sessionName: "work",
            tmuxWindowId: "@1",
            currentPath: "/repo",
            agentSession: .init(paneId: paneID, pluginID: pluginID),
            claudeSessionID: sessionID,
            workspaceIdentity: workspacePane
        )))
    }

    private func makeTargetInstance(
        hostID: UUID = UUID(),
        pluginID: String,
        paneID: String,
        workspacePane: WorkspacePaneIdentity,
        processID: Int32 = 8_080,
        runtimeID: String = "rt-8080",
        conversationID: String = "",
        readiness: AgentWorkflowReadiness = .ready,
        issue: String? = nil
    ) -> AgentWorkflowInstance {
        AgentWorkflowInstance(
            hostID: hostID,
            pluginID: pluginID,
            processID: processID,
            processRuntimeID: runtimeID,
            workspacePane: workspacePane,
            paneID: paneID,
            conversationID: conversationID,
            displayName: "work · target",
            workingDirectory: "/repo",
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: readiness,
            capabilityIssue: nil,
            inputIssue: issue
        )
    }

    @Test("Happy path persists snapshot before launch, binds target process, accepts receipt, and clears banner")
    func endToEndCrossAgentHandoffAndFirstSubmissionBinding() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let source = try makeSource(pluginID: "claude-code")
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sourceCore = FakeHandoffCore(pluginID: "claude-code", items: [
            AgentHandoffItem(id: "u-1", sequence: 1, kind: .userMessage, role: .user, text: "Refactor auth", sourcePluginID: "claude-code", sourceConversationID: source.sessionID),
            AgentHandoffItem(id: "a-1", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Updated Auth.swift", sourcePluginID: "claude-code", sourceConversationID: source.sessionID),
        ])
        let targetCore = FakeHandoffCore(pluginID: "codex")

        var launches = 0
        let box = TestMessageBox()
        var discoverCalls = 0

        let service = AgentHandoffService(
            store: store,
            inspectSource: { expected, _, _ in
                AgentHandoffService.SourceInspection(
                    identity: AgentSessionIdentity(source: expected, processID: "1001", runtimeID: "rt-1001"),
                    exporter: sourceCore,
                    invocation: nil,
                    displayName: "Claude Code",
                    unavailableReason: nil
                )
            },
            targetPlugins: {
                [
                    .init(pluginID: "codex", displayName: "Codex", core: targetCore, providers: [], defaultProviderID: nil),
                    .init(pluginID: "claude-code", displayName: "Claude Code", core: sourceCore, providers: [], defaultProviderID: nil),
                ]
            },
            launchTarget: { _, windowName, prepared, targetPluginID, _ in
                launches += 1
                #expect(targetPluginID == "codex")
                #expect(windowName == "Codex handoff")
                #expect(prepared.launch?.command == "codex")
                // Snapshot and record must already be persisted before launch!
                let persisted = try await store.records()
                #expect(persisted.count == 1)
                #expect(try await store.snapshot(id: persisted[0].snapshotID) != nil)
                return .init(paneID: "%99", workspacePane: targetWorkspace)
            },
            paneExists: { paneID, _ in paneID == "%99" },
            discoverTarget: { paneID, _, pluginID in
                discoverCalls += 1
                // First poll still booting; second poll ready with Codex empty initial conversationID.
                let readiness: AgentWorkflowReadiness = discoverCalls == 1 ? .unavailable : .ready
                return .init(
                    instance: makeTargetInstance(pluginID: pluginID, paneID: paneID, workspacePane: targetWorkspace, conversationID: "", readiness: readiness),
                    issue: readiness == .ready ? nil : "Starting Codex..."
                )
            },
            sendMessage: { message in
                var stored = message
                stored.status = .awaitingAcceptance
                await box.store(stored)
                return stored
            },
            lookupMessage: { id in await box.message(id) },
            authorizeReader: { _, _ in true },
            readinessTimeout: .seconds(5),
            readinessPollInterval: .milliseconds(20)
        )

        let request = ForkAgentSession(
            source: source,
            targetPluginID: "codex",
            continuationPrompt: "Run unit tests next"
        )
        let paneID = try await withDependencies { $0[RoomDirectoryClient.self].resolve = { $0 } } operation: {
            try await service.execute(request)
        }
        #expect(paneID == "%99")
        #expect(launches == 1)

        // Idempotent retry with same requestID returns existing pane without launching again.
        let retryPaneID = try await withDependencies { $0[RoomDirectoryClient.self].resolve = { $0 } } operation: {
            try await service.execute(request)
        }
        #expect(retryPaneID == "%99")
        #expect(launches == 1)

        let record = try #require(await store.record(forRequestID: request.requestID))
        await service.waitForDelivery(record.id)

        // Process is bound and message is submitting before native acceptance arrives.
        let submitting = try #require(await store.record(id: record.id))
        #expect(submitting.stage == .submitting)
        #expect(submitting.targetProcessID == 8_080)
        #expect(submitting.targetProcessRuntimeID == "rt-8080")
        let messageID = try #require(submitting.messageID)

        // Simulate Codex first-submission native acceptance arriving via AgentMessageService.
        let newCodexConversationID = UUID().uuidString
        let renderedPrompt = submitting.renderedPrompt
        await box.update(messageID) {
            $0.instance.conversationID = newCodexConversationID
            $0.nativeEvent = PluginWorkflowEvent(
                kind: .submitted,
                nativeTurnID: "turn-codex-001",
                transcriptPath: "/tmp/codex.jsonl",
                text: renderedPrompt
            )
            $0.status = .running
        }

        await service.reconcileMessageStates()

        let accepted = try #require(await store.record(id: record.id))
        #expect(accepted.stage == .accepted)
        #expect(accepted.targetConversationID == newCodexConversationID)
        #expect(accepted.targetDeliveryTurnID == "turn-codex-001")
        #expect(try await store.panePresentations().isEmpty)
    }

    @Test("Readiness timeout enters awaitingDelivery without pasting; manual retry succeeds; uncertain refuses retry")
    func awaitingDeliveryAndManualRetryAndUncertainRefusal() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let source = try makeSource(pluginID: "codex")
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sourceCore = FakeHandoffCore(pluginID: "codex", items: [
            AgentHandoffItem(id: "u-1", sequence: 1, kind: .userMessage, role: .user, text: "Check build"),
        ])
        let targetCore = FakeHandoffCore(pluginID: "claude-code")

        let box = TestMessageBox()

        let service = AgentHandoffService(
            store: store,
            inspectSource: { expected, _, _ in
                .init(identity: .init(source: expected, processID: "1001", runtimeID: "rt-1001"), exporter: sourceCore, invocation: nil, displayName: "Codex", unavailableReason: nil)
            },
            targetPlugins: {
                [
                    .init(pluginID: "codex", displayName: "Codex", core: sourceCore, providers: [], defaultProviderID: nil),
                    .init(pluginID: "claude-code", displayName: "Claude Code", core: targetCore, providers: [], defaultProviderID: nil),
                ]
            },
            launchTarget: { _, _, _, _, _ in .init(paneID: "%55", workspacePane: targetWorkspace) },
            paneExists: { paneID, _ in paneID == "%55" },
            discoverTarget: { paneID, _, pluginID in
                if await !box.targetReady {
                    return .init(
                        instance: makeTargetInstance(pluginID: pluginID, paneID: paneID, workspacePane: targetWorkspace, conversationID: UUID().uuidString, readiness: .unavailable, issue: "Finish workspace trust dialog in terminal."),
                        issue: "Finish workspace trust dialog in terminal."
                    )
                }
                return .init(
                    instance: makeTargetInstance(pluginID: pluginID, paneID: paneID, workspacePane: targetWorkspace, conversationID: UUID().uuidString, readiness: .ready),
                    issue: nil
                )
            },
            sendMessage: { message in
                await box.recordSendAttempt()
                var stored = message
                stored.status = .uncertain
                stored.issue = "Timed out waiting for hook receipt."
                await box.store(stored)
                return stored
            },
            lookupMessage: { await box.message($0) },
            authorizeReader: { _, _ in true },
            readinessTimeout: .milliseconds(80),
            readinessPollInterval: .milliseconds(20)
        )

        let request = ForkAgentSession(source: source, targetPluginID: "claude-code")
        _ = try await withDependencies { $0[RoomDirectoryClient.self].resolve = { $0 } } operation: {
            try await service.execute(request)
        }
        let record = try #require(await store.record(forRequestID: request.requestID))
        await service.waitForDelivery(record.id)

        // Timed out on trust dialog -> awaitingDelivery, ZERO writes performed!
        let waiting = try #require(await store.record(id: record.id))
        #expect(waiting.stage == .awaitingDelivery)
        #expect(waiting.paneStatus?.canRetry == true)
        #expect(await box.sendAttempts == 0)

        // User clears trust dialog and clicks Retry Delivery.
        await box.setTargetReady(true)
        _ = try await service.retryDelivery(.init(handoffID: record.id, paneID: "%55"), expectedWorkspacePane: targetWorkspace)
        await service.waitForDelivery(record.id)

        // Ambiguous message outcome -> uncertain, and further retries MUST be refused!
        let uncertain = try #require(await store.record(id: record.id))
        #expect(uncertain.stage == .uncertain)
        #expect(uncertain.paneStatus?.canRetry == false)
        #expect(await box.sendAttempts == 1)

        await #expect(throws: AgentForkError.self) {
            _ = try await service.retryDelivery(.init(handoffID: record.id, paneID: "%55"), expectedWorkspacePane: targetWorkspace)
        }
        #expect(await box.sendAttempts == 1)
    }

    @Test("Budget failure or busy source aborts before creating worktree or launching tmux window")
    func failClosedBeforeWorktreeOrLaunch() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let source = try makeSource(pluginID: "codex")
        let hugeItem = AgentHandoffItem(id: "huge", sequence: 1, kind: .userMessage, role: .user, text: String(repeating: "x", count: 80_000))
        let sourceCore = FakeHandoffCore(pluginID: "codex", items: [hugeItem])
        let targetCore = FakeHandoffCore(pluginID: "claude-code", maxInputBytes: 8_192)

        let box = TestMessageBox()
        var launched = false
        var sourceBusyReason: String? = "Wait for the source Agent to finish its current turn."

        let service = AgentHandoffService(
            store: store,
            inspectSource: { expected, _, _ in
                .init(identity: .init(source: expected, processID: "1001", runtimeID: "rt-1001"), exporter: sourceCore, invocation: nil, displayName: "Codex", unavailableReason: sourceBusyReason)
            },
            targetPlugins: {
                [.init(pluginID: "claude-code", displayName: "Claude Code", core: targetCore, providers: [], defaultProviderID: nil)]
            },
            launchTarget: { _, _, _, _, _ in
                launched = true
                return .init(paneID: "%77", workspacePane: nil)
            },
            paneExists: { _, _ in true },
            discoverTarget: { _, _, _ in .init(instance: nil, issue: nil) },
            sendMessage: { _ in nil },
            lookupMessage: { _ in nil },
            authorizeReader: { _, _ in false }
        )

        // 1. Prepare surfaces busy reason gracefully without throwing.
        let prep = try #require(await service.prepare(source))
        #expect(prep.preview == nil)
        #expect(prep.unavailableReason?.contains("finish its current turn") == true)

        // 2. Execute rejects busy source without touching worktree or tmux.
        await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].create = { _, _ in
                await box.markWorktreeCreated()
                return "/repo/.worktrees/w"
            }
        } operation: {
            let busyReq = ForkAgentSession(source: source, worktree: .init(name: "w", expectedHead: "head"), targetPluginID: "claude-code")
            await #expect(throws: AgentForkError.self) {
                _ = try await service.execute(busyReq)
            }
            #expect(await !box.worktreeCreated && !launched)

            // 3. Even when idle, pinning an item that exceeds budget aborts before worktree creation.
            sourceBusyReason = nil
            let overBudgetReq = ForkAgentSession(
                source: source,
                worktree: .init(name: "w", expectedHead: "head"),
                targetPluginID: "claude-code",
                pinnedItemIDs: ["huge"]
            )
            await #expect(throws: AgentHandoffBudgetError.self) {
                _ = try await service.execute(overBudgetReq)
            }
            #expect(await !box.worktreeCreated && !launched)
            #expect((try? await store.records().isEmpty) == true)
        }
    }

    @Test("handoff.read authenticates PluginIngressPeer and rejects target overrides or unauthorized callers")
    func coldReadAuthenticationAndValidation() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let source = try makeSource(pluginID: "codex")
        let snapshot = AgentContextSnapshot(
            id: UUID(),
            createdAt: Date(),
            sourcePluginID: "codex",
            sourceConversationID: source.sessionID,
            sourceWorkingDirectory: "/repo",
            parentSnapshotID: nil,
            evidence: .init(path: "/tmp/s.jsonl", byteCount: 64, modifiedAt: Date(), contentSHA256: "abc"),
            omittedAtSource: 0,
            items: [AgentHandoffItem(id: "i-1", sequence: 1, kind: .userMessage, role: .user, text: "Secret task context")]
        )
        let record = AgentHandoffRecord(
            id: UUID(),
            requestID: UUID(),
            snapshotID: snapshot.id,
            parentHandoffID: nil,
            source: source,
            targetPluginID: "claude-code",
            targetProviderID: nil,
            requestedWorkingDirectory: nil,
            targetWorkingDirectory: "/repo",
            worktree: nil,
            windowName: "handoff",
            continuationPrompt: "Continue",
            pinnedItemIDs: [],
            renderedPrompt: "Prompt",
            renderedSHA256: "sha",
            targetPaneID: "%9",
            targetWorkspacePane: nil,
            targetAgentID: nil,
            targetProcessID: 9_001,
            targetProcessRuntimeID: PluginIngressPeer.Process(processID: 9_001, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0).runtimeID,
            targetConversationID: UUID().uuidString,
            targetDeliveryTurnID: nil,
            messageID: UUID(),
            stage: .accepted,
            errorMessage: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
        try await store.saveSnapshot(snapshot)
        try await store.insertRecord(record)

        let service = AgentHandoffService(
            store: store,
            inspectSource: { _, _, _ in throw AgentForkError("unused") },
            targetPlugins: { [] },
            launchTarget: { _, _, _, _, _ in throw AgentForkError("unused") },
            paneExists: { _, _ in true },
            discoverTarget: { _, _, _ in .init(instance: nil, issue: nil) },
            sendMessage: { _ in nil },
            lookupMessage: { _ in nil },
            authorizeReader: { rec, peer in
                guard let pid = rec.targetProcessID, let runtime = rec.targetProcessRuntimeID else { return false }
                return peer.contains(processID: pid, runtimeID: runtime)
            }
        )

        let targetAgentProc = PluginIngressPeer.Process(processID: 9_001, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        let targetToolProc = PluginIngressPeer.Process(processID: 9_002, parentProcessID: 9_001, userID: 501, startSeconds: 101, startMicroseconds: 0)
        let intruderProc = PluginIngressPeer.Process(processID: 1_001, parentProcessID: 1, userID: 501, startSeconds: 50, startMicroseconds: 0)
        let procTable: [Int32: PluginIngressPeer.Process] = [
            9_001: targetAgentProc,
            9_002: targetToolProc,
            1_001: intruderProc,
        ]
        // Tool subprocess (9002) spawned by target Agent (9001) inherits process-tree authority.
        let authorizedPeer = try #require(PluginIngressPeer.capture(peerPID: 9_002, userID: 501, inspect: { procTable[$0] }))
        let intruderPeer = try #require(PluginIngressPeer.capture(peerPID: 1_001, userID: 501, inspect: { procTable[$0] }))

        // Valid authorized caller succeeds.
        let ok = await service.handleContextRead(
            JSONRPCRequest(id: "1", method: "handoff.read", params: ["handoffId": .string(record.id.uuidString), "itemId": .string("i-1")]),
            peer: authorizedPeer
        )
        #expect(ok.ok)
        #expect(ok.result?["item"]?.objectValue?["text"]?.stringValue == "Secret task context")

        // Intruder / source process is denied.
        let deniedIntruder = await service.handleContextRead(
            JSONRPCRequest(id: "2", method: "handoff.read", params: ["handoffId": .string(record.id.uuidString)]),
            peer: intruderPeer
        )
        #expect(!deniedIntruder.ok)
        #expect(deniedIntruder.error?.code == "handoff_denied")

        // Missing peer is denied.
        let deniedNilPeer = await service.handleContextRead(
            JSONRPCRequest(id: "3", method: "handoff.read", params: ["handoffId": .string(record.id.uuidString)]),
            peer: nil
        )
        #expect(!deniedNilPeer.ok)
        #expect(deniedNilPeer.error?.code == "handoff_denied")

        // Target overrides like pane_id are rejected as invalid_params.
        let overrideRejected = await service.handleContextRead(
            JSONRPCRequest(id: "4", method: "handoff.read", params: ["handoffId": .string(record.id.uuidString), "pane_id": .string("%9")]),
            peer: authorizedPeer
        )
        #expect(!overrideRejected.ok)
        #expect(overrideRejected.error?.code == "invalid_params")

        // Conflicting itemId + afterSequence is rejected.
        let conflict = await service.handleContextRead(
            JSONRPCRequest(id: "5", method: "handoff.read", params: ["handoffId": .string(record.id.uuidString), "itemId": .string("i-1"), "afterSequence": .int(0)]),
            peer: authorizedPeer
        )
        #expect(!conflict.ok)
        #expect(conflict.error?.code == "invalid_params")
    }

    @Test("AgentForkService routes Antigravity same-Agent to native Fork without double ACP mutation on worktree, and cross-Agent to handoff")
    func antigravityNativeWorktreeForkAndCrossAgentHandoffThroughAgentForkService() async throws {
        actor SideEffectForkCore: AgentSourceSessionForking {
            nonisolated var forkHasSideEffects: Bool {
                true
            }

            var validateCalls: [String] = []
            var forkCalls: [String] = []

            func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
            func handleIngress(_: IngressFrame) async -> PluginEvent? {
                nil
            }

            func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
            func refreshProjects() async { }
            func commandForLaunch(projectPath _: String) async -> LaunchCommand? {
                nil
            }

            func install(configRoot _: String?) async throws -> InstallResult {
                .installed(message: "ok")
            }

            func uninstall(configRoot _: String?) async throws { }
            func installStatus(configRoot _: String?) async -> PluginInstallStatus {
                .installed(version: "1.0")
            }

            func applySettings(_: Data) async -> SettingsResult {
                .applied
            }

            func shutdown() async { }

            func validateFork(sessionID _: String, projectPath: String, locatingWith _: AgentResumeInvocation?, inheriting _: Bool, targetProviderID _: String?) async throws {
                validateCalls.append(projectPath)
            }

            func commandForFork(sessionID _: String, projectPath: String) async throws -> AgentForkLaunch {
                forkCalls.append(projectPath)
                return .init(command: .init(command: "agy", args: ["--conversation", "child"], env: [:]))
            }

            func commandForFork(sessionID _: String, projectPath: String, locatingWith _: AgentResumeInvocation) async throws -> AgentForkLaunch {
                forkCalls.append(projectPath)
                return .init(command: .init(command: "agy", args: ["--conversation", "child"], env: [:]))
            }
        }
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let agySource = try makeSource(pluginID: "antigravity")
        let agyForkCore = SideEffectForkCore()
        let agyExportCore = FakeHandoffCore(pluginID: "antigravity", items: [
            AgentHandoffItem(id: "step-0", sequence: 1, kind: .userMessage, role: .user, text: "Design API"),
            AgentHandoffItem(id: "step-1", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Here is the API design"),
        ])
        let codexCore = FakeHandoffCore(pluginID: "codex", items: [])

        let handoffService = AgentHandoffService(
            store: store,
            inspectSource: { expected, _, _ in
                .init(identity: .init(source: expected, processID: "2002", runtimeID: "rt-2002"), exporter: agyExportCore, invocation: nil, displayName: "Antigravity", unavailableReason: nil)
            },
            targetPlugins: {
                [
                    .init(pluginID: "antigravity", displayName: "Antigravity", core: agyExportCore, providers: [], defaultProviderID: nil),
                    .init(pluginID: "codex", displayName: "Codex", core: codexCore, providers: [], defaultProviderID: nil),
                ]
            },
            launchTarget: { _, windowName, _, targetPluginID, _ in
                #expect(targetPluginID == "codex")
                #expect(windowName == "Codex handoff")
                return .init(paneID: "%88", workspacePane: nil)
            },
            paneExists: { _, _ in true },
            discoverTarget: { _, _, _ in .init(instance: nil, issue: nil) },
            sendMessage: { _ in nil },
            lookupMessage: { _ in nil },
            authorizeReader: { _, _ in true },
            readinessTimeout: .milliseconds(20),
            readinessPollInterval: .milliseconds(10)
        )

        var nativeLaunchDirs: [String?] = []
        let forkService = AgentForkService(
            source: { _ in agySource },
            core: { $0 == "antigravity" ? agyForkCore : nil },
            refresh: { },
            sourceInvocation: { _ in AgentResumeInvocation(executable: "/usr/local/bin/agy", arguments: [], version: "1.5.26") },
            launch: { _, _, prepared, _, _, _ in
                nativeLaunchDirs.append(prepared.workingDirectory)
                return "%77"
            },
            prepareHandoff: { source, pane in await handoffService.prepare(source, expectedWorkspacePane: pane) },
            executeHandoff: { request, pane in try await handoffService.execute(request, expectedWorkspacePane: pane) }
        )

        let worktreePlan = AgentForkWorktree(repositoryRoot: "/repo", primaryRoot: "/repo", head: "deadbeef", relativeDirectory: "", hasUncommittedChanges: false)
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].inspect = { _ in worktreePlan }
            $0[AgentForkWorktreeClient.self].create = { _, wt in "/repo/.worktrees/\(wt.name)" }
        } operation: {
            // 1. Prepare must NOT call mutating commandForFork even when sourceSettings == nil.
            let prep = try await forkService.prepare(agySource)
            #expect(prep.handoffPreview?.totalItemCount == 2)
            let nativeTarget = try #require(prep.handoffTargets?.first(where: { $0.pluginID == "antigravity" }))
            #expect(nativeTarget.isNativeFork)
            #expect(await agyForkCore.validateCalls == ["/repo"])
            #expect(await agyForkCore.forkCalls.isEmpty)

            // 2. Native Fork into New Worktree validates first, creates worktree, then calls commandForFork ONCE with the worktree path.
            let nativePane = try await forkService.fork(.init(
                source: agySource,
                worktree: .init(name: "feat-agy", expectedHead: "deadbeef", allowUncommittedChanges: false),
                targetPluginID: "antigravity"
            ))
            #expect(nativePane == "%77")
            #expect(nativeLaunchDirs == ["/repo/.worktrees/feat-agy"])
            #expect(await agyForkCore.forkCalls == ["/repo/.worktrees/feat-agy"])

            // 3. Cross-Agent handoff from Antigravity to Codex routes through AgentHandoffService without native Fork launch.
            let handoffPane = try await forkService.fork(.init(
                source: agySource,
                targetPluginID: "codex",
                continuationPrompt: "Implement the design"
            ))
            #expect(handoffPane == "%88")
            #expect(nativeLaunchDirs == ["/repo/.worktrees/feat-agy"])
        }
        await handoffService.shutdown()
    }

    @Test("Multi-hop handoff (A -> B -> C) replaces verified injected prompt with original snapshot items")
    func multiHopChainReplacement() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let sourceA = try makeSource(paneID: "%1", pluginID: "codex")
        let conversationB = UUID().uuidString
        let sourceB = try makeSource(paneID: "%2", pluginID: "claude-code", sessionID: conversationB)

        let coreA = FakeHandoffCore(pluginID: "codex", items: [
            AgentHandoffItem(id: "a-u1", sequence: 1, kind: .userMessage, role: .user, text: "Original bug report", sourcePluginID: "codex", sourceConversationID: sourceA.sessionID),
            AgentHandoffItem(id: "a-a1", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Found root cause in parser", sourcePluginID: "codex", sourceConversationID: sourceA.sessionID),
        ])
        let coreB = FakeHandoffCore(pluginID: "claude-code", items: [])
        let coreC = FakeHandoffCore(pluginID: "antigravity", items: [])

        let box = TestMessageBox()
        let service = AgentHandoffService(
            store: store,
            inspectSource: { expected, _, _ in
                let exporter = expected.pluginID == "codex" ? coreA : coreB
                return .init(
                    identity: .init(source: expected, processID: "3000", runtimeID: "rt-3000"),
                    exporter: exporter,
                    invocation: nil,
                    displayName: expected.pluginID,
                    unavailableReason: nil
                )
            },
            targetPlugins: {
                [
                    .init(pluginID: "codex", displayName: "Codex", core: coreA, providers: [], defaultProviderID: nil),
                    .init(pluginID: "claude-code", displayName: "Claude Code", core: coreB, providers: [], defaultProviderID: nil),
                    .init(pluginID: "antigravity", displayName: "Antigravity", core: coreC, providers: [], defaultProviderID: nil),
                ]
            },
            launchTarget: { _, _, _, targetPluginID, _ in
                .init(paneID: targetPluginID == "claude-code" ? "%2" : "%3", workspacePane: nil)
            },
            paneExists: { _, _ in true },
            discoverTarget: { paneID, _, pluginID in
                .init(
                    instance: makeTargetInstance(
                        pluginID: pluginID,
                        paneID: paneID,
                        workspacePane: .init(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                        conversationID: pluginID == "claude-code" ? conversationB : UUID().uuidString,
                        readiness: .ready
                    ),
                    issue: nil
                )
            },
            sendMessage: { message in
                var accepted = message
                accepted.status = .running
                accepted.nativeEvent = .init(kind: .submitted, nativeTurnID: "turn-1", transcriptPath: "/tmp/t.jsonl", text: message.prompt)
                await box.store(accepted)
                return accepted
            },
            lookupMessage: { await box.message($0) },
            authorizeReader: { _, _ in true },
            readinessTimeout: .seconds(2),
            readinessPollInterval: .milliseconds(10)
        )

        // Hop 1: Codex -> Claude Code
        let hop1 = ForkAgentSession(source: sourceA, targetPluginID: "claude-code", continuationPrompt: "Patch parser")
        _ = try await withDependencies { $0[RoomDirectoryClient.self].resolve = { $0 } } operation: {
            try await service.execute(hop1)
        }
        let rec1 = try #require(await store.record(forRequestID: hop1.requestID))
        await service.waitForDelivery(rec1.id)
        let accepted1 = try #require(await store.record(id: rec1.id))
        #expect(accepted1.stage == .accepted)

        // Populate Claude's transcript with the exact delivered prompt + Claude's reply.
        let accepted1MessageID = try #require(accepted1.messageID)
        let deliveredToB = try #require(await box.message(accepted1MessageID)?.prompt)
        await coreB.setItems([
            AgentHandoffItem(id: "b-u1", sequence: 1, kind: .userMessage, role: .user, text: deliveredToB, sourcePluginID: "claude-code", sourceConversationID: conversationB),
            AgentHandoffItem(id: "b-a1", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Patched parser cleanly", sourcePluginID: "claude-code", sourceConversationID: conversationB),
        ])

        // Hop 2: Claude Code -> Antigravity
        let hop2 = ForkAgentSession(source: sourceB, targetPluginID: "antigravity", continuationPrompt: "Write regression tests")
        _ = try await withDependencies { $0[RoomDirectoryClient.self].resolve = { $0 } } operation: {
            try await service.execute(hop2)
        }
        let rec2 = try #require(await store.record(forRequestID: hop2.requestID))
        await service.waitForDelivery(rec2.id)

        let snap2 = try #require(await store.snapshot(id: rec2.snapshotID))
        #expect(rec2.parentHandoffID == accepted1.id)
        #expect(snap2.parentSnapshotID == accepted1.snapshotID)
        // Original Codex items + prior continuation prompt + Claude reply; injected envelope was replaced, NOT nested!
        #expect(snap2.items.map(\.text) == [
            "Original bug report",
            "Found root cause in parser",
            "Patch parser",
            "Patched parser cleanly",
        ])
    }

    @Test("Late and post-restart native receipts promote uncertain handoffs to accepted and clear banner")
    func lateReceiptPromotesUncertainToAccepted() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let source = try makeSource(pluginID: "codex")
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let messageID = UUID()
        let snapshot = AgentContextSnapshot(
            id: UUID(),
            createdAt: Date(),
            sourcePluginID: "codex",
            sourceConversationID: source.sessionID,
            sourceWorkingDirectory: "/repo",
            parentSnapshotID: nil,
            evidence: .init(path: "/tmp/s.jsonl", byteCount: 64, modifiedAt: Date(), contentSHA256: "abc"),
            omittedAtSource: 0,
            items: [AgentHandoffItem(id: "u1", sequence: 1, kind: .userMessage, role: .user, text: "Context")]
        )
        let submittingRecord = AgentHandoffRecord(
            id: UUID(),
            requestID: UUID(),
            snapshotID: snapshot.id,
            parentHandoffID: nil,
            source: source,
            targetPluginID: "codex",
            targetProviderID: nil,
            requestedWorkingDirectory: nil,
            targetWorkingDirectory: "/repo",
            worktree: nil,
            windowName: "handoff",
            continuationPrompt: "Continue",
            pinnedItemIDs: [],
            renderedPrompt: "Handoff prompt",
            renderedSHA256: "sha",
            targetPaneID: "%44",
            targetWorkspacePane: targetWorkspace,
            targetAgentID: nil,
            targetProcessID: 4_444,
            targetProcessRuntimeID: "rt-4444",
            targetConversationID: nil,
            targetDeliveryTurnID: nil,
            messageID: messageID,
            stage: .submitting,
            errorMessage: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
        try await store.saveSnapshot(snapshot)
        try await store.insertRecord(submittingRecord)

        // Restart reconciles submitting -> uncertain.
        let restartedStore = AgentHandoffStore(directory: dir)
        let box = TestMessageBox()
        let service = AgentHandoffService(
            store: restartedStore,
            inspectSource: { _, _, _ in throw AgentForkError("unused") },
            targetPlugins: { [] },
            launchTarget: { _, _, _, _, _ in throw AgentForkError("unused") },
            paneExists: { _, _ in true },
            discoverTarget: { _, _, _ in .init(instance: nil, issue: nil) },
            sendMessage: { _ in nil },
            lookupMessage: { await box.message($0) },
            authorizeReader: { _, _ in false }
        )
        try await service.start()
        #expect(try await restartedStore.record(id: submittingRecord.id)?.stage == .uncertain)

        // Late native receipt arrives after restart -> reconcileMessageStates promotes uncertain -> accepted.
        let boundConversationID = UUID().uuidString
        var acceptedMsg = AgentMessage(
            id: messageID,
            instance: makeTargetInstance(pluginID: "codex", paneID: "%44", workspacePane: targetWorkspace, conversationID: boundConversationID),
            text: "Handoff prompt",
            now: Date()
        )
        acceptedMsg.status = .running
        acceptedMsg.nativeEvent = PluginWorkflowEvent(
            kind: .submitted,
            nativeTurnID: "turn-late-1",
            transcriptPath: "/tmp/codex.jsonl",
            text: "Handoff prompt"
        )
        await box.store(acceptedMsg)

        await service.reconcileMessageStates()

        let promoted = try #require(await restartedStore.record(id: submittingRecord.id))
        #expect(promoted.stage == .accepted)
        #expect(promoted.targetConversationID == boundConversationID)
        #expect(promoted.targetDeliveryTurnID == "turn-late-1")
        #expect(try await restartedStore.panePresentations().isEmpty)
    }

    @Test("Concurrent retryDelivery calls allow only one delivery attempt")
    func concurrentRetryDeliverySingleFlight() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let source = try makeSource(pluginID: "codex")
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let record = AgentHandoffRecord(
            id: UUID(),
            requestID: UUID(),
            snapshotID: UUID(),
            parentHandoffID: nil,
            source: source,
            targetPluginID: "claude-code",
            targetProviderID: nil,
            requestedWorkingDirectory: nil,
            targetWorkingDirectory: "/repo",
            worktree: nil,
            windowName: "handoff",
            continuationPrompt: "Continue",
            pinnedItemIDs: [],
            renderedPrompt: "Prompt",
            renderedSHA256: "sha",
            targetPaneID: "%66",
            targetWorkspacePane: targetWorkspace,
            targetAgentID: nil,
            targetProcessID: nil,
            targetProcessRuntimeID: nil,
            targetConversationID: nil,
            targetDeliveryTurnID: nil,
            messageID: nil,
            stage: .awaitingDelivery,
            errorMessage: "Waiting for prompt",
            createdAt: Date(),
            updatedAt: Date()
        )
        try await store.insertRecord(record)

        let barrier = AsyncBarrier()
        let box = TestMessageBox()
        let service = AgentHandoffService(
            store: store,
            inspectSource: { _, _, _ in throw AgentForkError("unused") },
            targetPlugins: { [] },
            launchTarget: { _, _, _, _, _ in throw AgentForkError("unused") },
            paneExists: { _, _ in
                await barrier.enterAndWait()
                return true
            },
            discoverTarget: { paneID, _, pluginID in
                .init(instance: makeTargetInstance(pluginID: pluginID, paneID: paneID, workspacePane: targetWorkspace, conversationID: UUID().uuidString, readiness: .ready), issue: nil)
            },
            sendMessage: { message in
                await box.recordSendAttempt()
                var done = message
                done.status = .running
                done.nativeEvent = .init(kind: .submitted, nativeTurnID: "turn-1", transcriptPath: "/tmp/t.jsonl", text: message.prompt)
                await box.store(done)
                return done
            },
            lookupMessage: { await box.message($0) },
            authorizeReader: { _, _ in false }
        )

        let req = RetryAgentHandoffDelivery(handoffID: record.id, paneID: "%66")
        let firstTask = Task { @MainActor in
            try await service.retryDelivery(req, expectedWorkspacePane: targetWorkspace)
        }
        await barrier.waitUntilArrived()

        // Second concurrent retry while first is suspended in paneExists must fail immediately.
        await #expect(throws: AgentForkError.self) {
            _ = try await service.retryDelivery(req, expectedWorkspacePane: targetWorkspace)
        }

        await barrier.release()
        #expect(try await firstTask.value == "%66")
        await service.waitForDelivery(record.id)
        #expect(await box.sendAttempts == 1)
        #expect(try await store.record(id: record.id)?.stage == .accepted)
    }

    @Test("Ambiguous post-write sendMessage errors settle as uncertain, whereas proven pre-write errors remain retryable")
    func postWriteErrorsSettleUncertainAndPreWriteRemainsRetryable() async throws {
        struct AmbiguousIOError: Error { }

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let source = try makeSource(pluginID: "codex")
        let targetWorkspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sourceCore = FakeHandoffCore(pluginID: "codex", items: [
            AgentHandoffItem(id: "u1", sequence: 1, kind: .userMessage, role: .user, text: "Context"),
        ])
        let targetCore = FakeHandoffCore(pluginID: "claude-code")
        let box = TestMessageBox()

        enum FailureMode: Sendable { case preWriteNotWritten, postWriteAmbiguous }
        actor ModeBox {
            var mode: FailureMode = .preWriteNotWritten
            func set(_ next: FailureMode) {
                mode = next
            }
        }
        let modeBox = ModeBox()

        let service = AgentHandoffService(
            store: store,
            inspectSource: { expected, _, _ in
                .init(identity: .init(source: expected, processID: "100", runtimeID: "rt-100"), exporter: sourceCore, invocation: nil, displayName: "Codex", unavailableReason: nil)
            },
            targetPlugins: {
                [.init(pluginID: "claude-code", displayName: "Claude Code", core: targetCore, providers: [], defaultProviderID: nil)]
            },
            launchTarget: { _, _, _, _, _ in .init(paneID: "%71", workspacePane: targetWorkspace) },
            paneExists: { _, _ in true },
            discoverTarget: { paneID, _, pluginID in
                .init(instance: makeTargetInstance(pluginID: pluginID, paneID: paneID, workspacePane: targetWorkspace, conversationID: UUID().uuidString, readiness: .ready), issue: nil)
            },
            sendMessage: { message in
                switch await modeBox.mode {
                case .preWriteNotWritten:
                    throw AgentWorkflowInputNotWritten(reason: "Pane left composer before paste.")
                case .postWriteAmbiguous:
                    var writing = message
                    writing.status = .writing
                    await box.store(writing)
                    throw AmbiguousIOError()
                }
            },
            lookupMessage: { await box.message($0) },
            authorizeReader: { _, _ in false }
        )

        // 1. Proven pre-write error -> awaitingDelivery (canRetry == true).
        let req = ForkAgentSession(source: source, targetPluginID: "claude-code")
        _ = try await withDependencies { $0[RoomDirectoryClient.self].resolve = { $0 } } operation: {
            try await service.execute(req)
        }
        let rec = try #require(await store.record(forRequestID: req.requestID))
        await service.waitForDelivery(rec.id)
        let preWrite = try #require(await store.record(id: rec.id))
        #expect(preWrite.stage == .awaitingDelivery)
        #expect(preWrite.paneStatus?.canRetry == true)

        // 2. Retry encounters post-write ambiguous error (message already in .writing) -> uncertain (canRetry == false).
        await modeBox.set(.postWriteAmbiguous)
        _ = try await service.retryDelivery(.init(handoffID: rec.id, paneID: "%71"), expectedWorkspacePane: targetWorkspace)
        await service.waitForDelivery(rec.id)
        let postWrite = try #require(await store.record(id: rec.id))
        #expect(postWrite.stage == .uncertain)
        #expect(postWrite.paneStatus?.canRetry == false)
    }

    @Test("Concurrent execute calls with same requestID share one launch during cold store load")
    func concurrentExecuteSameRequestIDDeduplicates() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let source = try makeSource(pluginID: "codex")
        let sourceCore = FakeHandoffCore(pluginID: "codex", items: [
            AgentHandoffItem(id: "u1", sequence: 1, kind: .userMessage, role: .user, text: "Task"),
        ])
        let targetCore = FakeHandoffCore(pluginID: "claude-code")
        let barrier = AsyncBarrier()
        var launches = 0

        let service = AgentHandoffService(
            store: store,
            inspectSource: { expected, _, _ in
                await barrier.enterAndWait()
                return .init(identity: .init(source: expected, processID: "100", runtimeID: "rt-100"), exporter: sourceCore, invocation: nil, displayName: "Codex", unavailableReason: nil)
            },
            targetPlugins: {
                [.init(pluginID: "claude-code", displayName: "Claude Code", core: targetCore, providers: [], defaultProviderID: nil)]
            },
            launchTarget: { _, _, _, _, _ in
                launches += 1
                return .init(paneID: "%82", workspacePane: nil)
            },
            paneExists: { _, _ in true },
            discoverTarget: { _, _, _ in .init(instance: nil, issue: nil) },
            sendMessage: { _ in nil },
            lookupMessage: { _ in nil },
            authorizeReader: { _, _ in false },
            readinessTimeout: .milliseconds(20),
            readinessPollInterval: .milliseconds(10)
        )

        let req = ForkAgentSession(source: source, targetPluginID: "claude-code")
        let firstTask = Task { @MainActor in
            try await withDependencies { $0[RoomDirectoryClient.self].resolve = { $0 } } operation: {
                try await service.execute(req)
            }
        }
        await barrier.waitUntilArrived()

        let secondTask = Task { @MainActor in
            try await withDependencies { $0[RoomDirectoryClient.self].resolve = { $0 } } operation: {
                try await service.execute(req)
            }
        }
        let mismatched = ForkAgentSession(requestID: req.requestID, source: source, targetPluginID: "antigravity")
        await #expect(throws: AgentForkError.self) {
            _ = try await service.execute(mismatched)
        }

        await barrier.release()
        #expect(try await firstTask.value == "%82")
        #expect(try await secondTask.value == "%82")
        #expect(launches == 1)
        await service.shutdown()
    }

    @Test("Post-worktree persistence failure reports the kept worktree path")
    func postWorktreePersistenceFailureReportsKeptWorktreePath() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let blockedStorePath = dir.appendingPathComponent("not-a-dir")
        let store = AgentHandoffStore(directory: blockedStorePath)
        let source = try makeSource(pluginID: "codex")
        let sourceCore = FakeHandoffCore(pluginID: "codex", items: [
            AgentHandoffItem(id: "u1", sequence: 1, kind: .userMessage, role: .user, text: "Task"),
        ])
        let targetCore = FakeHandoffCore(pluginID: "claude-code")
        let createdWorktreePath = "/repo/.worktrees/feature-handoff"

        let service = AgentHandoffService(
            store: store,
            inspectSource: { expected, _, _ in
                .init(identity: .init(source: expected, processID: "100", runtimeID: "rt-100"), exporter: sourceCore, invocation: nil, displayName: "Codex", unavailableReason: nil)
            },
            targetPlugins: {
                [.init(pluginID: "claude-code", displayName: "Claude Code", core: targetCore, providers: [], defaultProviderID: nil)]
            },
            launchTarget: { _, _, _, _, _ in
                Issue.record("Must not launch tmux window when persistence fails")
                return .init(paneID: "%0", workspacePane: nil)
            },
            paneExists: { _, _ in true },
            discoverTarget: { _, _, _ in .init(instance: nil, issue: nil) },
            sendMessage: { _ in nil },
            lookupMessage: { _ in nil },
            authorizeReader: { _, _ in false }
        )

        let req = ForkAgentSession(
            source: source,
            worktree: .init(name: "feature-handoff", expectedHead: "head-sha"),
            targetPluginID: "claude-code"
        )
        await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].create = { _, _ in
                // Sabotage the store path with a regular file right after worktree creation so step 4 fails.
                try Data("block".utf8).write(to: blockedStorePath)
                return createdWorktreePath
            }
        } operation: {
            do {
                _ = try await service.execute(req)
                Issue.record("Expected post-worktree persistence error")
            } catch {
                #expect(error is AgentForkError)
                #expect(error.localizedDescription.contains(createdWorktreePath))
            }
        }
    }

    @Test("Multi-hop handoff preserves parent chain and cold-read access after native compaction in B, and clears parent link when unverified")
    func multiHopAcrossNativeCompactionPreservesParentAndColdRead() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let sourceA = try makeSource(paneID: "%1", pluginID: "codex")
        let conversationB = UUID().uuidString
        let sourceB = try makeSource(paneID: "%2", pluginID: "claude-code", sessionID: conversationB)

        let coreA = FakeHandoffCore(pluginID: "codex", items: [
            AgentHandoffItem(id: "a-u1", sequence: 1, kind: .userMessage, role: .user, text: "Original A requirement", sourcePluginID: "codex", sourceConversationID: sourceA.sessionID),
            AgentHandoffItem(id: "a-a1", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Original A diagnosis", sourcePluginID: "codex", sourceConversationID: sourceA.sessionID),
        ])
        let coreB = FakeHandoffCore(pluginID: "claude-code")
        let coreC = FakeHandoffCore(pluginID: "antigravity")
        let box = TestMessageBox()

        let service = AgentHandoffService(
            store: store,
            inspectSource: { expected, _, _ in
                let exporter = expected.pluginID == "codex" ? coreA : coreB
                return .init(identity: .init(source: expected, processID: "3000", runtimeID: "rt-3000"), exporter: exporter, invocation: nil, displayName: expected.pluginID, unavailableReason: nil)
            },
            targetPlugins: {
                [
                    .init(pluginID: "codex", displayName: "Codex", core: coreA, providers: [], defaultProviderID: nil),
                    .init(pluginID: "claude-code", displayName: "Claude Code", core: coreB, providers: [], defaultProviderID: nil),
                    .init(pluginID: "antigravity", displayName: "Antigravity", core: coreC, providers: [], defaultProviderID: nil),
                ]
            },
            launchTarget: { _, _, _, targetPluginID, _ in
                .init(paneID: targetPluginID == "claude-code" ? "%2" : "%3", workspacePane: nil)
            },
            paneExists: { _, _ in true },
            discoverTarget: { paneID, _, pluginID in
                .init(
                    instance: makeTargetInstance(
                        pluginID: pluginID,
                        paneID: paneID,
                        workspacePane: .init(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                        conversationID: pluginID == "claude-code" ? conversationB : UUID().uuidString,
                        readiness: .ready
                    ),
                    issue: nil
                )
            },
            sendMessage: { message in
                var accepted = message
                accepted.status = .running
                accepted.nativeEvent = .init(kind: .submitted, nativeTurnID: "turn-1", transcriptPath: "/tmp/t.jsonl", text: message.prompt)
                await box.store(accepted)
                return accepted
            },
            lookupMessage: { await box.message($0) },
            authorizeReader: { _, _ in true },
            readinessTimeout: .seconds(2),
            readinessPollInterval: .milliseconds(10)
        )

        // Hop 1: A -> B
        let hop1 = ForkAgentSession(source: sourceA, targetPluginID: "claude-code", continuationPrompt: "Continue in B")
        _ = try await withDependencies { $0[RoomDirectoryClient.self].resolve = { $0 } } operation: {
            try await service.execute(hop1)
        }
        let rec1 = try #require(await store.record(forRequestID: hop1.requestID))
        await service.waitForDelivery(rec1.id)
        let accepted1 = try #require(await store.record(id: rec1.id))
        #expect(accepted1.stage == .accepted)

        // B compacts: exported items contain only compaction summary + post-compact turn,
        // while preCompactionUserDigests retains the verified digest of the original injection.
        await coreB.setItems(
            [
                AgentHandoffItem(id: "b-sum", sequence: 1, kind: .summary, role: .assistant, text: "B compacted summary", sourcePluginID: "claude-code", sourceConversationID: conversationB),
                AgentHandoffItem(id: "b-post", sequence: 2, kind: .assistantMessage, role: .assistant, text: "B post-compact progress", sourcePluginID: "claude-code", sourceConversationID: conversationB),
            ],
            preCompactionUserDigests: [
                AgentHandoffUserDigest(
                    promptSHA256: accepted1.renderedSHA256,
                    nativeTurnID: "turn-1",
                    sourcePluginID: "claude-code",
                    sourceConversationID: conversationB
                ),
            ]
        )

        // Hop 2: B -> C
        let hop2 = ForkAgentSession(source: sourceB, targetPluginID: "antigravity", continuationPrompt: "Verify in C")
        _ = try await withDependencies { $0[RoomDirectoryClient.self].resolve = { $0 } } operation: {
            try await service.execute(hop2)
        }
        let rec2 = try #require(await store.record(forRequestID: hop2.requestID))
        await service.waitForDelivery(rec2.id)

        let snap2 = try #require(await store.snapshot(id: rec2.snapshotID))
        #expect(rec2.parentHandoffID == accepted1.id)
        #expect(snap2.parentSnapshotID == accepted1.snapshotID)
        #expect(snap2.items.map(\.text) == [
            "Original A requirement",
            "Original A diagnosis",
            "Continue in B",
            "B compacted summary",
            "B post-compact progress",
        ])
        // Cold-read on C's handoffID directly retrieves A's original item.
        let coldRead = try await store.readContext(handoffID: rec2.id, itemID: "a-u1", afterSequence: nil, offset: nil, limit: nil, maxChars: nil)
        #expect(coldRead["item"]?.objectValue?["text"]?.stringValue == "Original A requirement")

        // Unverified/unrelated conversation B (no matching digest) must NOT persist dangling parentSnapshotID/parentHandoffID.
        await coreB.setItems(
            [AgentHandoffItem(id: "b-fresh", sequence: 1, kind: .userMessage, role: .user, text: "Unrelated fresh prompt", sourcePluginID: "claude-code", sourceConversationID: conversationB)],
            preCompactionUserDigests: []
        )
        let hopUnverified = ForkAgentSession(source: sourceB, targetPluginID: "antigravity", continuationPrompt: "Fresh handoff")
        _ = try await withDependencies { $0[RoomDirectoryClient.self].resolve = { $0 } } operation: {
            try await service.execute(hopUnverified)
        }
        let recUnverified = try #require(await store.record(forRequestID: hopUnverified.requestID))
        let snapUnverified = try #require(await store.snapshot(id: recUnverified.snapshotID))
        #expect(recUnverified.parentHandoffID == nil)
        #expect(snapUnverified.parentSnapshotID == nil)
        #expect(snapUnverified.items.map(\.text) == ["Unrelated fresh prompt"])
        await service.shutdown()
    }

    @Test("Vanished pinned item ID fails closed before creating worktree or launching tmux window")
    func missingPinnedItemAbortsBeforeWorktreeOrLaunch() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let source = try makeSource(pluginID: "codex")
        let sourceCore = FakeHandoffCore(pluginID: "codex", items: [
            AgentHandoffItem(id: "remaining-1", sequence: 1, kind: .userMessage, role: .user, text: "Still here"),
        ])
        let targetCore = FakeHandoffCore(pluginID: "claude-code")
        let box = TestMessageBox()
        var launched = false

        let service = AgentHandoffService(
            store: store,
            inspectSource: { expected, _, _ in
                .init(identity: .init(source: expected, processID: "100", runtimeID: "rt-100"), exporter: sourceCore, invocation: nil, displayName: "Codex", unavailableReason: nil)
            },
            targetPlugins: {
                [.init(pluginID: "claude-code", displayName: "Claude Code", core: targetCore, providers: [], defaultProviderID: nil)]
            },
            launchTarget: { _, _, _, _, _ in
                launched = true
                return .init(paneID: "%0", workspacePane: nil)
            },
            paneExists: { _, _ in true },
            discoverTarget: { _, _, _ in .init(instance: nil, issue: nil) },
            sendMessage: { _ in nil },
            lookupMessage: { _ in nil },
            authorizeReader: { _, _ in false }
        )

        let req = ForkAgentSession(
            source: source,
            worktree: .init(name: "stale-pin", expectedHead: "head"),
            targetPluginID: "claude-code",
            pinnedItemIDs: ["vanished-after-compact"]
        )
        await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].create = { _, _ in
                await box.markWorktreeCreated()
                return "/repo/.worktrees/stale-pin"
            }
        } operation: {
            await #expect(throws: AgentHandoffBudgetError.missingPinnedItems(["vanished-after-compact"])) {
                _ = try await service.execute(req)
            }
            #expect(await !box.worktreeCreated && !launched)
            #expect((try? await store.records().isEmpty) == true)
        }
    }

    @Test("Same-directory handoff compares resolved source and target paths without false workspace-changed warning")
    func sameDirectorySymlinkNormalizationAvoidsFalseWorkspaceChanged() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentHandoffStore(directory: dir)
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%0",
            sessionName: "room",
            tmuxWindowId: "@0",
            currentPath: "/private/tmp/repo",
            agentSession: .init(paneId: "%0", pluginID: "codex"),
            claudeSessionID: UUID().uuidString
        )))
        let sourceCore = FakeHandoffCore(pluginID: "codex", items: [
            AgentHandoffItem(id: "u1", sequence: 1, kind: .userMessage, role: .user, text: "Check path"),
        ])
        let targetCore = FakeHandoffCore(pluginID: "claude-code")
        let service = AgentHandoffService(
            store: store,
            inspectSource: { expected, _, _ in
                .init(identity: .init(source: expected, processID: "100", runtimeID: "rt-100"), exporter: sourceCore, invocation: nil, displayName: "Codex", unavailableReason: nil)
            },
            targetPlugins: {
                [.init(pluginID: "claude-code", displayName: "Claude Code", core: targetCore, providers: [], defaultProviderID: nil)]
            },
            launchTarget: { _, _, _, _, _ in .init(paneID: "%2", workspacePane: nil) },
            paneExists: { _, _ in true },
            discoverTarget: { _, _, _ in .init(instance: nil, issue: "Waiting") },
            sendMessage: { _ in nil },
            lookupMessage: { _ in nil },
            authorizeReader: { _, _ in false },
            readinessTimeout: .milliseconds(10),
            readinessPollInterval: .milliseconds(5)
        )

        let req = ForkAgentSession(source: source, targetPluginID: "claude-code", continuationPrompt: "Continue")
        _ = try await withDependencies {
            // Simulate macOS RoomDirectoryPath.expanded turning /private/tmp/... -> /tmp/...
            $0[RoomDirectoryClient.self].resolve = { path in
                path.hasPrefix("/private/tmp/") ? String(path.dropFirst("/private".count)) : path
            }
        } operation: {
            try await service.execute(req)
        }
        let rec = try #require(await store.record(forRequestID: req.requestID))
        #expect(!rec.renderedPrompt.contains("Workspace changed:"))
        #expect(rec.renderedPrompt.contains("Workspace: /tmp/repo."))
        await service.shutdown()
    }
}

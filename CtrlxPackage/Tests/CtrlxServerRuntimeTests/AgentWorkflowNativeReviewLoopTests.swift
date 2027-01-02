import CryptoKit
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import CtrlxServerWorkflowsTestSupport
import Darwin
import Dependencies
import Foundation
import Testing
@testable import ClaudeCodePluginCore
@testable import CodexPluginCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

private actor NativeReviewCore: PluginCore, AgentWorkflowProviding {
    nonisolated let codex: Bool
    nonisolated let provider: any AgentWorkflowProviding
    private var working: Set<String> = []
    func isWorking(_ session: String) -> Bool {
        working.contains(session)
    }

    init(codex: Bool) {
        self.codex = codex
        if codex {
            self.provider = CodexPluginCore()
        } else {
            self.provider = ClaudeCodePluginCore()
        }
    }

    func initialize(_ env: PluginEnv, host: any PluginHost) async throws { }
    func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
        guard
            let value = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
            let session = value["session_id"] as? String else { return nil }
        let event = PluginWorkflowHook.event(payload: frame.payload, nativeTurnKey: codex ? "turn_id" : "prompt_id")
        if event?.kind == .submitted {
            working.insert(session)
        }
        if event?.kind == .stopCandidate || event?.kind == .failed {
            working.remove(session)
        }
        print("HOOK", frame.pluginID, value["hook_event_name"] ?? "?", event?.nativeTurnID ?? "none")
        return PluginWorkflowHook.addingEvidence(to: .init(pluginID: frame.pluginID, sessionID: session, tmuxPane: frame.context["TMUX_PANE"]), from: frame, nativeTurnKey: codex ? "turn_id" : "prompt_id")
    }

    func deliverResponse(sessionID: String, requestID: String, _ response: AgentResponse) async { }
    func refreshProjects() async { }
    func commandForLaunch(projectPath: String) async -> LaunchCommand? {
        nil
    }

    func install(configRoot: String?) async throws -> InstallResult {
        .alreadyInstalled
    }

    func uninstall(configRoot: String?) async throws { }
    func installStatus(configRoot: String?) async -> PluginInstallStatus {
        .installed(version: "fixture")
    }

    func applySettings(_ raw: Data) async -> SettingsResult {
        .applied
    }

    func shutdown() async { }
    nonisolated var workflowCapabilities: AgentWorkflowCapabilities {
        provider.workflowCapabilities
    }

    nonisolated var workflowComposer: AgentWorkflowComposer {
        provider.workflowComposer
    }

    nonisolated func workflowTranscript(conversationID: String, nativeTurnID: String, prompt: String, candidate: String) -> any AgentWorkflowTranscriptParser {
        provider.workflowTranscript(conversationID: conversationID, nativeTurnID: nativeTurnID, prompt: prompt, candidate: candidate)
    }
}

/// Opt-in native CLI acceptance. The fixture supplies only private tmux/profile
/// paths and loopback model endpoints; no installed App or user session is used.
@MainActor
struct AgentWorkflowNativeReviewLoopTests {
    private struct Fixture: Decodable, Sendable {
        struct Agent: Decodable, Sendable {
            let pluginID: String
            let paneID: String
            let processID: Int32
            let conversationID: String
            let version: String
        }

        let root: String
        let tmux: String
        let tmuxExecutable: String?
        let agents: [Agent]
    }

    private nonisolated func tmux(_ fixture: Fixture, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: fixture.tmuxExecutable ?? "/opt/homebrew/bin/tmux")
        process.arguments = ["-S", fixture.tmux] + arguments
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw AgentWorkflowError(String(decoding: output, as: UTF8.self)) }
        return String(decoding: output, as: UTF8.self)
    }

    private nonisolated func processRuntime(_ pid: Int32) throws -> String {
        var info = proc_bsdinfo()
        let size = MemoryLayout.size(ofValue: info)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size else { throw AgentWorkflowError("The fixture Agent exited.") }
        return "\(info.pbi_uid):\(pid):\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
    }

    private nonisolated func capture(_ fixture: Fixture, _ instance: AgentWorkflowInstance) throws -> AgentWorkflowTerminalCapture {
        let keys = ["pane_width", "pane_height", "cursor_x", "cursor_y", "cursor_flag", "bracket_paste_flag", "pane_in_mode", "pane_current_command"]
        let metadata = try tmux(fixture, ["display-message", "-p", "-t", instance.paneID, keys.map { "#{\($0)}" }.joined(separator: "\u{1f}")])
        let screen = try tmux(fixture, ["capture-pane", "-e", "-p", "-N", "-t", instance.paneID])
        return try AgentWorkflowTerminalCapture.parse(metadata + screen)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_NATIVE_FIXTURE"] != nil))
    func nativeTwoAgentReviewLoop() async throws {
        try await withDependencies {
            $0[PluginIngressPeerClient.self] = .liveValue
        } operation: { try await runNativeSample() }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CTRLX_ORBIE_NATIVE_FIXTURE"] != nil))
    func nativeOrbieFirstAndNextMessages() async throws {
        try await withDependencies {
            $0[PluginIngressPeerClient.self] = .liveValue
        } operation: { try await runNativeSample(orbie: true) }
    }

    private func runNativeSample(orbie: Bool = false) async throws {
        let manifest = try URL(fileURLWithPath: #require(ProcessInfo.processInfo.environment[orbie ? "CTRLX_ORBIE_NATIVE_FIXTURE" : "CTRLX_WORKFLOW_NATIVE_FIXTURE"]))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: manifest))
        let freshCodex = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_NATIVE_FRESH"] == "1"
        let root = URL(fileURLWithPath: fixture.root)
        try #require(root.lastPathComponent.hasPrefix("cx-wf-steps-") && fixture.tmux == root.appendingPathComponent("tmux.sock").path)
        try #require(fixture.agents.count == 2)
        let hostID = UUID(), sessionID = UUID()
        let cores = ["codex": NativeReviewCore(codex: true), "claude-code": NativeReviewCore(codex: false)]
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
        let observations = try fixture.agents.map { agent in
            let core = try #require(cores[agent.pluginID])
            try #require(core.provider.workflowRuntimeIssue(cliVersion: agent.version) == nil)
            return try AgentWorkflowObservation(
                pluginID: agent.pluginID,
                processID: agent.processID,
                processRuntimeID: processRuntime(agent.processID),
                workspacePane: .init(serverID: fixture.tmux, sessionID: sessionID, windowID: UUID(), paneID: UUID()),
                paneID: agent.paneID,
                conversationID: agent.conversationID,
                displayName: agent.pluginID,
                workingDirectory: root.appendingPathComponent("project").path,
                capabilities: cores[agent.pluginID]?.workflowCapabilities,
                readiness: .ready
            )
        }
        let instances = try await store.reconcile(observations)
        let inspect: @MainActor @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance = { instance in
            guard try processRuntime(instance.processID) == instance.processRuntimeID else { throw AgentWorkflowError("The fixture Agent changed.") }
            let core = try #require(cores[instance.pluginID])
            var live = instance
            live.capabilityIssue = try await store.bridgeIssue(for: instance, allowsFirstSubmission: true)
            live.readiness = try AgentWorkflowComposerInspection.readiness(capture(fixture, instance), composer: core.workflowComposer)
            if await core.isWorking(instance.conversationID) {
                live.readiness = .busy
            }
            if live.readiness == .ready {
                let allowsInitialBinding = try await store.allowsInitialConversationBinding(for: instance)
                if let issue = await AgentSessionIdentityClient.liveValue.workflowInputIssue(for: instance, allowsInitialBinding: allowsInitialBinding) {
                    throw AgentWorkflowError(issue)
                }
            }
            return live
        }
        let gate = AgentWorkflowInputGate()
        let submit: AgentInputWriter.Submit = { instance, file, images, beforeWrite, imagesReady in
            var terminal = try capture(fixture, instance)
            let core = try #require(cores[instance.pluginID])
            try #require(AgentWorkflowComposerInspection.readiness(terminal, composer: core.workflowComposer) == .ready)
            var imageNumbers: [Int] = []
            for (index, image) in images.enumerated() {
                let commands = try AgentWorkflowTmuxSubmission.commands(instance: instance, file: image, capture: terminal, submit: false)
                try beforeWrite { _ = try tmux(fixture, commands.flatMap { $0 }) }
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                repeat {
                    try await Task.sleep(for: .milliseconds(100))
                    terminal = try capture(fixture, instance)
                    if let numbers = AgentWorkflowComposerInspection.imageNumbers(terminal, composer: core.workflowComposer), numbers.count == index + 1, numbers.starts(with: imageNumbers) {
                        imageNumbers = numbers
                        break
                    }
                    try #require(ContinuousClock.now < deadline)
                } while true
            }
            if !images.isEmpty {
                try await imagesReady(imageNumbers)
            }
            let commands = try AgentWorkflowTmuxSubmission.commands(instance: instance, file: file, capture: terminal)
            try beforeWrite {
                let result = try tmux(fixture, commands.flatMap { $0 })
                guard !result.contains(AgentWorkflowTmuxSubmission.rejection) else { throw AgentWorkflowError("Private tmux rejected the submission.") }
            }
        }
        let transport = AgentWorkflowTerminalTransport(store: store, gate: gate, temporaryDirectory: root.appendingPathComponent("input"), inspect: inspect, submit: submit, onFailure: { Issue.record(Comment(rawValue: $0)) })
        let runner = AgentWorkflowRunner(store: store, transport: transport.transport, onFailure: { Issue.record(Comment(rawValue: $0)) })
        let receiptReader = CodexProcessSessionReader()
        let inspectConversation: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance = { instance in
            if instance.pluginID == "codex" {
                guard await receiptReader.ownsSession(processID: String(instance.processID), runtimeID: instance.processRuntimeID, conversationID: instance.conversationID) else {
                    throw AgentWorkflowInspectionUnavailable()
                }
            }
            var live = try await inspect(instance)
            live.capabilityIssue = try await store.bridgeIssue(for: instance)
            return live
        }
        let router = AgentWorkflowEventRouter(store: store, runner: runner, inspect: inspectConversation)
        let monitor = AgentWorkflowCompletionMonitor(store: store, runner: runner, inspect: inspectConversation, onFailure: { Issue.record(Comment(rawValue: $0)) })
        let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
            var result: [AgentWorkflowObservation] = []
            for original in instances {
                let current = previous.first { $0.matchesProcess(original) } ?? original
                try result.append(AgentWorkflowObservation(await inspect(current)))
            }
            return result
        }
        let interaction = AgentMessageService(
            store: AgentMessageStore(directory: root.appendingPathComponent("messages")),
            catalog: catalog,
            writer: AgentInputWriter(gate: gate, inspect: inspect, submit: submit),
            temporaryDirectory: root.appendingPathComponent("message-input"),
            inspect: inspectConversation,
            occupied: { _ in nil },
            provider: { cores[$0] },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        if orbie {
            try await interaction.start()
        }
        let dispatcher = PluginEventDispatcher(onWorkflow: { event, peer in
            do {
                if let instance = instances.first(where: { $0.paneID == event.tmuxPane && $0.pluginID == event.pluginID }) {
                    guard try processRuntime(instance.processID) == instance.processRuntimeID else { return }
                    try await store.recordBridge(event, processID: instance.processID, runtimeID: instance.processRuntimeID, peer: peer)
                }
                if orbie {
                    try await interaction.receive(event, peer: peer)
                }
                if let context = try await router.receive(event, peer: peer), let core = cores[event.pluginID] {
                    await monitor.verify(context, provider: core)
                }
            } catch { Issue.record(Comment(rawValue: error.localizedDescription)) }
        })
        let ingress = IngressSocketServer(socketPath: root.appendingPathComponent("ingress.sock").path, coreLookup: { cores[$0] }, dispatcher: dispatcher)
        try await ingress.start()
        let api = APISocketServer.liveValue
        let agentService = AgentWorkflowAgentService(store: store, inspect: inspectConversation, synchronizeEvents: {
            try await ingress.waitForPendingFrames()
            try await router.requireVerifiedSubmission($0)
        }, provider: { cores[$0] })
        await api.setRequestHandler { request, peer in await agentService.handle(request, peer: peer) }
        try await api.start(root.appendingPathComponent("api.sock").path)
        do {
            for instance in instances {
                if freshCodex, instance.pluginID == "codex" {
                    #expect(instance.conversationID.isEmpty)
                    continue
                }
                let file = root.appendingPathComponent("warmup-\(instance.id).txt")
                try Data("Confirm isolated workflow bridge readiness.".utf8).write(to: file)
                let commands = try AgentWorkflowTmuxSubmission.commands(instance: instance, file: file, capture: capture(fixture, instance))
                try #require(try !tmux(fixture, commands.flatMap { $0 }).contains(AgentWorkflowTmuxSubmission.rejection))
            }
            var ready = false
            for _ in 0..<300 {
                var current = true
                for instance in instances {
                    let bridgeIssue = try await store.bridgeIssue(for: instance, allowsFirstSubmission: true)
                    let live = try await inspect(instance)
                    if bridgeIssue != nil || live.readiness != .ready {
                        current = false
                    }
                }
                if current {
                    ready = true
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            try #require(ready, "Native hooks did not become ready.")
            if orbie {
                try await verifyOrbie(fixture: fixture, hostID: hostID, store: store, interaction: interaction)
                await interaction.shutdown()
                await runner.shutdown()
                await router.shutdown()
                await monitor.shutdown()
                await ingress.stop()
                await api.stop()
                return
            }
            let clearsConversation = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_NATIVE_CLEAR"] == "1"
            if clearsConversation {
                let codex = try #require(instances.first { $0.pluginID == "codex" })
                let core = try #require(cores["codex"])
                _ = try tmux(fixture, ["send-keys", "-t", codex.paneID, "-l", "--", "/new"])
                try await Task.sleep(for: .milliseconds(200))
                _ = try tmux(fixture, ["send-keys", "-t", codex.paneID, "Enter"])
                try await Task.sleep(for: .milliseconds(200))
                var cleared = false
                for _ in 0..<100 {
                    let screen = try capture(fixture, codex)
                    if
                        !screen.plainLines.contains(where: { $0.contains("WORKFLOW_READY") }),
                        AgentWorkflowComposerInspection.readiness(screen, composer: core.workflowComposer) == .ready {
                        cleared = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                try #require(cleared, "The private Codex /new did not become ready.")
                // /new can keep the previous writer until the first new task.
                let writer = await receiptReader.sessionID(processID: String(codex.processID), runtimeID: codex.processRuntimeID)
                #expect(writer == nil || writer == codex.conversationID)
            }
            let image = try Data(contentsOf: root.appendingPathComponent("task.png")), imageID = UUID()
            _ = try await store.uploadAttachment(.begin(id: imageID, name: "task.png", mediaType: "image/png", size: image.count))
            _ = try await store.uploadAttachment(.append(id: imageID, offset: 0, data: image))
            _ = try await store.uploadAttachment(.finish(id: imageID, sha256: SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()))
            var draft = AgentWorkflowDefinition(name: "Native development and review", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID(), initialInput: .init(text: "Implement the attached fixture image. USER_IMAGE_TASK", attachmentIDs: [imageID]))
            try TestReviewLoopFixture.apply(to: &draft, developerID: #require(instances.first { $0.pluginID == "codex" }?.id), reviewerID: #require(instances.first { $0.pluginID == "claude-code" }?.id))
            draft.nodes[2].input.attachmentIDs = [imageID]
            let definition = try await store.saveDefinition(draft, expectedRevision: nil)
            let run = try await store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: Date(), authorizationExpiresAt: Date().addingTimeInterval(180), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            await runner.schedule(runID: run.id)
            var latest = run
            for _ in 0..<1_800 {
                latest = try await store.snapshot().runs[0]
                if latest.status.isTerminal || latest.status == .paused {
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(latest).write(to: root.appendingPathComponent("native-run.json"))
            try #require(latest.status == .completed, Comment(rawValue: latest.issue ?? "Native sample did not finish."))
            #expect(latest.round == 2 && latest.invocations.count == 7)
            #expect(zip(latest.instances, run.instances).allSatisfy { pair in pair.0.matchesProcess(pair.1) })
            if clearsConversation || freshCodex {
                #expect(latest.instances.first { $0.pluginID == "codex" }?.conversationID != run.instances.first { $0.pluginID == "codex" }?.conversationID)
            } else {
                #expect(latest.instances == run.instances)
            }
            #expect(latest.hasExitedLoop && latest.finishRequest == nil)
            #expect(latest.invocations.first { $0.nodeID == definition.nodes[5].id }?.result?.text == "COMMIT_DONE: fixture commit verified.")
            #expect(latest.invocations.first { $0.nodeID == definition.nodes[0].id }?.result?.text == "PREPARE_DONE: fixture branches verified.")
            #expect(latest.invocations.allSatisfy { $0.result?.text.contains("FIXTURE_ERROR") == false })
            #expect(latest.invocations.filter { $0.nodeID == definition.entryNodeID }.count == 1)
            #expect(latest.invocations.filter { $0.delivery.input.attachmentIDs == [imageID] }.count == 3)
            for invocation in latest.invocations where invocation.nodeID == definition.nodes[2].id {
                #expect(!invocation.delivery.input.text.contains("USER_IMAGE_TASK"))
                let source = invocation.round == 1 ? "Initial development (round 1)" : "Repair (round 1)"
                #expect(invocation.delivery.input.text.contains("Answer from \(source)") && invocation.delivery.input.attachmentIDs == [imageID])
            }
            for instance in instances {
                #expect(try processRuntime(instance.processID) == instance.processRuntimeID)
            }
        } catch {
            await interaction.shutdown()
            await runner.shutdown()
            await router.shutdown()
            await monitor.shutdown()
            await ingress.stop()
            await api.stop()
            throw error
        }
        await runner.shutdown()
        await router.shutdown()
        await monitor.shutdown()
        await ingress.stop()
        await api.stop()
    }

    private func verifyTabPages(_ instance: AgentWorkflowInstance, transcript: String, fixture: Fixture, interaction: AgentMessageService) async throws {
        let root = URL(fileURLWithPath: fixture.root)
        let path = try ChatLogFile.physicalDirectory(transcript)
        try #require(path.hasPrefix(fixture.root + "/"))
        let location = AgentForkHistoryLocation(root: fixture.root, filePath: path)
        let source = instance.pluginID == "codex"
            ? CodexContextExporter.chatSource(sessionID: instance.conversationID, location: location)
            : ClaudeContextExporter.chatSource(sessionID: instance.conversationID, location: location)
        let index = AgentChatIndex(directory: root.appendingPathComponent("chat-index"))
        let live = try await interaction.catalog.snapshot(refresh: true)
        let caller = try #require(live.first { $0.agentID != instance.agentID })
        var p: [String: JSONValue] = [
            "id": .string("\(instance.hostID)/\(instance.agentID.paneID)"), "conversationID": .string(instance.conversationID),
            "runtimeID": .string(instance.processRuntimeID), "limit": .int(1),
        ]
        for question in ["Next Orbie question", "First Orbie question"] {
            let page = try await OrbieTabs.content(p, caller: caller, instances: live, inspect: { try await interaction.inspectBinding($0) }, history: { current, before in
                try await index.page(.init(before: before), instance: current, completion: nil) { source }
            })
            guard case let .array(rows) = page["messages"], case let .object(row) = rows.first else {
                throw AgentWorkflowError("Missing native tab content for \(instance.pluginID)")
            }
            let prompt = try #require(row["text"]?.stringValue)
            #expect(rows.count == 1 && prompt.contains(question))
            #expect(!prompt.contains("human draft") && !prompt.contains("Keep panel draft"))
            #expect(row["answer"]?.stringValue?.contains("RECOVERY_IDLE_FIXTURE") == true)
            p["before"] = page["olderPageBeforeID"]
        }
        await index.stop()
    }

    private func verifyOrbie(
        fixture: Fixture, hostID: UUID, store: AgentWorkflowStore, interaction: AgentMessageService
    ) async throws {
        for agent in fixture.agents {
            let instance = try #require(await store.snapshot().instances.first { $0.pluginID == agent.pluginID })
            let paths = CtrlxPaths(stateRootOverride: URL(fileURLWithPath: fixture.root).appendingPathComponent("orbie-\(agent.pluginID)/state"))
            let storage = OrbieStore(paths: paths, hostID: hostID)
            let orbie = OrbieService(store: storage, interaction: interaction, launch: { _ in instance.workspacePane }, locateCreation: { _ in instance.workspacePane })
            await orbie.refresh()
            try await orbie.create(pluginID: agent.pluginID, providerID: "loopback-fixture")
            for question in ["First Orbie question", "Next Orbie question"] {
                orbie.draft = question
                await orbie.send()
                try #require(orbie.issue == nil, Comment(rawValue: orbie.issue ?? ""))
                let id = try #require(orbie.record?.messageIDs.last)
                var finished = false
                for _ in 0..<300 {
                    await orbie.refresh(inspect: false)
                    let run = try #require(orbie.messages.first { $0.id == id })
                    if run.status == .succeeded {
                        #expect(run.answer == "RECOVERY_IDLE_FIXTURE")
                        finished = true
                        break
                    }
                    try #require(run.status != .failed && run.status != .uncertain, Comment(rawValue: run.issue ?? "Paused"))
                    try await Task.sleep(for: .milliseconds(100))
                }
                try #require(finished, "Orbie did not receive a verified native result")
            }
            let count = try await store.snapshot().runs.count
            let reopened = OrbieService(store: storage, interaction: interaction, launch: { _ in
                Issue.record("Reopening must not create another Agent")
                return instance.workspacePane
            }, locateCreation: { _ in instance.workspacePane })
            await reopened.refresh()
            #expect(reopened.record?.binding == orbie.record?.binding)
            #expect(reopened.messages.count == 2)
            #expect(try await store.snapshot().runs.count == count)

            // Human input is entered only into this fixture's private pane.
            _ = try tmux(fixture, ["send-keys", "-t", instance.paneID, "-l", "human draft"])
            try await Task.sleep(for: .milliseconds(200))
            reopened.draft = "Keep panel draft"
            await reopened.send()
            #expect(reopened.draft == "Keep panel draft")
            #expect(reopened.issue != nil)
            #expect(try await store.snapshot().runs.count == count)
            #expect(try capture(fixture, instance).plainLines.contains { $0.contains("human draft") })
            let transcript = try #require(reopened.messages.last?.nativeEvent?.transcriptPath)
            let restoredInstance = try #require(reopened.instance)
            try await verifyTabPages(restoredInstance, transcript: transcript, fixture: fixture, interaction: interaction)
            _ = try tmux(fixture, ["send-keys", "-t", instance.paneID, "C-u"])
            try await Task.sleep(for: .milliseconds(200))

            let approval = URL(fileURLWithPath: fixture.root).appendingPathComponent("approval-\(agent.pluginID)")
            try Data().write(to: approval)
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: approval.appendingPathExtension("ready").path) {
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(FileManager.default.fileExists(atPath: approval.appendingPathExtension("ready").path))
            reopened.draft = "Request fixture approval"
            await reopened.send()
            try #require(reopened.issue == nil, Comment(rawValue: reopened.issue ?? ""))
            var waitingForApproval = false
            for _ in 0..<300 {
                let text = try capture(fixture, instance).plainLines.joined(separator: "\n")
                if ["Would you like to run", "Do you want to proceed", "Allow this"].contains(where: { text.contains($0) }) {
                    waitingForApproval = true
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            try #require(waitingForApproval, "Native approval UI did not appear")
            reopened.draft = "Retained while waiting for approval"
            await reopened.send()
            #expect(reopened.draft == "Retained while waiting for approval")
            #expect(try await store.snapshot().runs.count == count)
            #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: fixture.root).appendingPathComponent("\(agent.pluginID)-marker").path))
            let active = try #require(reopened.messages.last)
            await reopened.endMessage(active)
            #expect(reopened.messages.last?.status == .cancelled)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let archive = try await store.snapshot()
        #expect(archive.runs.isEmpty && archive.definitions.isEmpty)
        try encoder.encode(archive).write(to: URL(fileURLWithPath: fixture.root).appendingPathComponent("orbie-native-ledger.json"))
    }
}

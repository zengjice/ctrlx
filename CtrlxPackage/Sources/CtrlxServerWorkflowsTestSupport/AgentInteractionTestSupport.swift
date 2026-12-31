import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import CtrlxServerCore
import CtrlxServerWorkflows
import Foundation

package enum AgentInteractionTestSupportError: Error {
    case missingRevision
    case missingPeer
    case nativeReplyDidNotSettle
}

private struct ReplyTestParser: AgentWorkflowTranscriptParser {
    let turn: String
    var candidate: String
    var answer: String?

    func submittedTurnID(in line: Data) throws -> String? {
        try JSONDecoder().decode([String: String].self, from: line)["id"]
    }

    mutating func updateCandidate(_ candidate: String) -> AgentWorkflowTranscriptOutcome? {
        self.candidate = candidate
        return answer == candidate && !candidate.isEmpty ? .succeeded(candidate) : nil
    }

    mutating func consume(_ line: Data) throws -> AgentWorkflowTranscriptOutcome? {
        let record = try JSONDecoder().decode([String: String].self, from: line)
        guard record["turn"] == turn else { return nil }
        answer = record["final"]
        return updateCandidate(candidate)
    }
}

private actor ReplyTestProvider: AgentWorkflowProviding {
    nonisolated var workflowCapabilities: AgentWorkflowCapabilities {
        .init(maximumInputBytes: 100_000)
    }

    nonisolated var workflowComposer: AgentWorkflowComposer {
        .init(prompt: "test> ")
    }

    nonisolated func workflowTranscript(conversationID: String, nativeTurnID: String, prompt: String, candidate: String) -> any AgentWorkflowTranscriptParser {
        ReplyTestParser(turn: nativeTurnID, candidate: candidate)
    }
}

@MainActor
final package class AgentInteractionTestSupport {
    package nonisolated let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agent-interaction-\(UUID())")
    package nonisolated let hostID = UUID()
    package nonisolated var paths: CtrlxPaths {
        CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
    }

    package var observations: [AgentWorkflowObservation] = []
    package var writes: [String] = []
    package var launches: [UUID: WorkspacePaneIdentity] = [:]
    package var launchedModels: [UUID: AgentModelSelection] = [:]
    package var lostCreateReply = false
    package var rejectLaunch = false
    package var newConversationHasIdentity = true
    package var lostWriteReply = false
    package var beforeWrite: (() -> Void)?
    package var beforeCreateInputFile: (@Sendable () async -> Void)?
    package var afterWriteLaunch: (@MainActor @Sendable () async throws -> Void)?
    package var beforeScan: (@MainActor @Sendable () async throws -> Void)?
    package var scanCount = 0
    package var workflowOccupied = false
    package var workflowStore: AgentWorkflowStore?
    package var replyProvider: @Sendable (String) async -> (any AgentWorkflowProviding)? = { _ in ReplyTestProvider() }
    package var inspectReply: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance = { $0 }
    package var synchronizeEvents: @Sendable () async throws -> Void = { }
    package var onCompleted: @Sendable (AgentMessage) async -> Void = { _ in }
    package var onCancelRecovery: @Sendable (UUID) async -> Void = { _ in }
    package var catalog: AgentRuntimeCatalog!
    package var interaction: AgentMessageService!
    package var gate = AgentWorkflowInputGate()
    package var nativeChatEnabled = false
    package var nativeWrites: [String] = []
    package var nativeRejected = false
    package var nativeReplyLost = false
    package var duringNativeWrite: (@MainActor @Sendable () async throws -> Void)?

    package init(
        verificationTimeout: Duration = .seconds(60),
        nativeChat: Bool = false,
        onFailure: @escaping @Sendable (String) -> Void
    ) async throws {
        self.nativeChatEnabled = nativeChat
        try await restartInteraction(verificationTimeout: verificationTimeout, onFailure: onFailure)
    }

    package func restartInteraction(
        verificationTimeout: Duration = .seconds(60),
        onFailure: @escaping @Sendable (String) -> Void
    ) async throws {
        await interaction?.shutdown()
        catalog = AgentRuntimeCatalog(hostID: hostID) { [weak self] _ in
            guard let self else { throw CancellationError() }
            return try await self.scan()
        }
        var nativeInspect: AgentInputWriter.Inspect?
        var nativeSubmit: AgentInputWriter.NativeSubmit?
        if nativeChatEnabled {
            nativeInspect = { [weak self] instance in
                guard let self, let observed = observations.first(where: { $0.matchesProcess(instance) }) else { throw AgentWorkflowInspectionUnavailable() }
                var live = observed.instance(hostID: hostID, id: instance.id)
                if live.readiness == .draft {
                    live.readiness = .ready
                }
                return live
            }
            nativeSubmit = { [weak self] _, _, file, authorize in
                guard let self else { throw CancellationError() }
                try authorize { }
                if nativeRejected {
                    throw AgentWorkflowInputNotWritten(reason: "Native request rejected")
                }
                try nativeWrites.append(String(contentsOf: file, encoding: .utf8))
                try await duringNativeWrite?()
                if nativeReplyLost {
                    throw AgentWorkflowError("Native response lost")
                }
            }
        }
        let writer = AgentInputWriter(gate: gate, inspect: { [weak self] instance in
            guard let self, let current = observations.first(where: { $0.matchesProcess(instance) }) else { throw AgentWorkflowInspectionUnavailable() }
            return current.instance(hostID: hostID, id: instance.id)
        }, inspectChatFollowUp: { [weak self] instance in
            guard let self, let current = observations.first(where: { $0.matchesProcess(instance) }) else { throw AgentWorkflowInspectionUnavailable() }
            var live = current.instance(hostID: hostID, id: instance.id)
            if live.readiness == .busy {
                live.readiness = .ready
            }
            return live
        }, inspectNativeChat: nativeInspect, submitNativeChat: nativeSubmit, submit: { [weak self] _, file, _, authorize, _ in
            guard let self else { throw CancellationError() }
            beforeWrite?()
            try authorize { }
            try writes.append(String(contentsOf: file, encoding: .utf8))
            try await afterWriteLaunch?()
            if lostWriteReply {
                throw AgentWorkflowError("Lost write reply")
            }
        })
        let inputDir = root.appendingPathComponent("input")
        interaction = AgentMessageService(
            store: AgentMessageStore(directory: root.appendingPathComponent("messages")),
            catalog: catalog,
            writer: writer,
            temporaryDirectory: inputDir,
            files: AgentInputFiles(directory: inputDir) { [weak self] in
                let hook = await MainActor.run { self?.beforeCreateInputFile }
                await hook?()
            },
            inspect: { [weak self] instance in
                guard let self else { throw CancellationError() }
                return try await inspectReply(instance)
            },
            occupied: { [weak self] id in
                if await self?.workflowOccupied == true {
                    return "Agent is participating in a Workflow."
                }
                if let store = await self?.workflowStore, try await store.snapshot().runs.contains(where: { !$0.status.isTerminal && $0.instances.contains { $0.agentID == id } }) {
                    return "Agent is participating in a Workflow."
                }
                return nil
            },
            provider: replyProvider,
            synchronizeEvents: { [weak self] in
                guard let self else { throw CancellationError() }
                try await synchronizeEvents()
            },
            verificationTimeout: verificationTimeout,
            onCompleted: { [weak self] message in await self?.onCompleted(message) },
            onCancelRecovery: { [weak self] id in await self?.onCancelRecovery(id) },
            onFailure: onFailure
        )
        try await interaction.start()
    }

    private func scan() async throws -> [AgentWorkflowObservation] {
        scanCount += 1
        try await beforeScan?()
        return observations
    }

    package func create(_ id: UUID, pluginID: String, title: String, directory: String) throws -> WorkspacePaneIdentity {
        if rejectLaunch {
            throw OrbieSessionPlacement.NotStarted(reason: "Engine unavailable")
        }
        let pane = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let pid = Int32(100 + launches.count)
        launches[id] = pane
        observations.append(.init(
            pluginID: pluginID,
            processID: pid,
            processRuntimeID: "501:\(pid):100:0",
            workspacePane: pane,
            paneID: "%\(pid)",
            conversationID: newConversationHasIdentity ? UUID().uuidString : "",
            displayName: title,
            workingDirectory: directory,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        ))
        if lostCreateReply {
            throw AgentWorkflowError("Lost creation reply")
        }
        return pane
    }

    package func orbie(recovery: AgentRoleRecovery? = nil) async -> OrbieService {
        let service = OrbieService(store: .init(paths: paths, hostID: hostID), interaction: interaction, recovery: recovery, launch: { [self] creation in
            try create(creation.id, pluginID: creation.pluginID, title: "Orbie", directory: creation.directory)
        }, locateCreation: { [self] in launches[$0] })
        await service.refresh()
        return service
    }

    package func orbiters(source: AgentWorkflowInstance? = nil, recovery: AgentRoleRecovery? = nil) async -> OrbiterService {
        let service = OrbiterService(store: .init(paths: paths, hostID: hostID), interaction: interaction, recovery: recovery, vocabulary: .fileBacked(url: root.appendingPathComponent("vocabulary.json")), enabled: { true }, forkSource: {
            guard let source else { throw AgentWorkflowError("Orbie is unavailable") }
            return source
        }, launch: { [self] creation in
            if let modelSelection = creation.modelSelection {
                launchedModels[creation.id] = modelSelection
            }
            return try create(creation.id, pluginID: creation.pluginID, title: creation.title, directory: creation.directory)
        }, locateCreation: { [self] in launches[$0] })
        await service.refresh()
        return service
    }

    package func startSavedBot(_ service: OrbiterService, title: String = "Expert", draft: String = "") async throws -> String {
        var bot = OrbiterBot()
        bot.name = title
        bot.directory = root.path
        bot.instructions = "Review assigned work"
        let record = try await service.saveBot(bot)
        guard let revision = record.bot?.revision else {
            throw AgentInteractionTestSupportError.missingRevision
        }
        _ = try await service.prepareBot(record.id, revision: revision)
        service.drafts[record.id] = draft
        return record.id
    }

    package func complete(_ message: AgentMessage, answer: String = "verified answer", failure: Bool = false) async throws {
        let turn = UUID().uuidString
        let file = root.appendingPathComponent(turn).appendingPathExtension("jsonl")
        try (JSONEncoder().encode(["id": turn, "turn": turn, "final": answer]) + Data([10])).write(to: file)
        guard let peer = PluginIngressPeer.capture(peerPID: message.instance.processID, userID: 501, inspect: { pid in
            .init(processID: pid, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
        }) else {
            throw AgentInteractionTestSupportError.missingPeer
        }
        for (kind, text) in [(PluginWorkflowEvent.Kind.submitted, message.prompt), (failure ? .failed : .stopCandidate, answer)] {
            try await interaction.receive(.init(
                pluginID: message.instance.pluginID,
                sessionID: message.instance.conversationID,
                tmuxPane: message.instance.paneID,
                workflow: .init(kind: kind, nativeTurnID: turn, transcriptPath: file.path, text: text)
            ), peer: peer)
        }
        for _ in 0..<200 {
            if try await interaction.store.message(message.id)?.status == (failure ? .failed : .succeeded) {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AgentInteractionTestSupportError.nativeReplyDidNotSettle
    }

    package func cleanup() async throws {
        await interaction.shutdown()
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    package static func readOnly(
        root: URL,
        hostID: UUID,
        workflows: AgentWorkflowService,
        onFailure: @escaping @Sendable (String) -> Void
    ) async throws -> AgentMessageService {
        let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in try await workflows.snapshot(refreshInstances: true).instances.map(AgentWorkflowObservation.init) }
        let writer = AgentInputWriter(gate: .init(), inspect: { $0 }, submit: { _, _, _, _, _ in onFailure("Unexpected write") })
        let service = AgentMessageService(
            store: .init(directory: root.appendingPathComponent("messages")),
            catalog: catalog,
            writer: writer,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { $0 },
            occupied: { _ in nil },
            provider: { _ in nil },
            onFailure: onFailure
        )
        try await service.start()
        return service
    }
}

import CtrlxLoopbackTestSupport
import CtrlxServerWorkflowsTestSupport
import CodexPluginCore
import CoreGraphics
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
struct AgentChatStagedAttachmentHostTests {
    private let fullCaps = CodexNativeControlCapabilities(
        threadNameSet: true,
        threadSettingsUpdate: true,
        modelList: true,
        threadReadSettings: true
    )

    private func makePNG() throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil, width: 16, height: 16,
            bitsPerComponent: 8, bytesPerRow: 16 * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.1, green: 0.7, blue: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let image = try #require(context.makeImage())
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private nonisolated func makeRow(
        instance: AgentWorkflowInstance,
        windowID: String,
        windowName: String
    ) -> String {
        let sep = String(PaneInfo.fieldSeparator)
        return [
            instance.paneID, "work", "0", "0", "codex", instance.workingDirectory, "80", "6",
            "1", "", "", windowName, "1",
            "", "", "", windowID, instance.workspacePane.serverID,
            instance.workspacePane.sessionID.uuidString,
            instance.workspacePane.windowID.uuidString,
            instance.workspacePane.paneID.uuidString, "$1", "0",
        ].joined(separator: sep)
    }

    @Test("AgentChat advertises staged attachment capability, verifies message ownership, allows same-Host cross-conversation reference, and trims oversized frames")
    func agentChatStagedAttachmentHostFlow() async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        defer { Task { try? await f.cleanup() } }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agent-chat-att-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        _ = try f.create(UUID(), pluginID: "codex", title: "Tab A", directory: "/fixture-a")
        _ = try f.create(UUID(), pluginID: "codex", title: "Tab B", directory: "/fixture-b")
        let instances = try await f.catalog.snapshot(refresh: true)
        let instA = try #require(instances.first(where: { $0.workingDirectory == "/fixture-a" }))
        let instB = try #require(instances.first(where: { $0.workingDirectory == "/fixture-b" }))
        let targetA = AgentChatTarget(workspacePane: instA.workspacePane, pluginID: instA.pluginID, conversationID: instA.conversationID)
        let targetB = AgentChatTarget(workspacePane: instB.workspacePane, pluginID: instB.pluginID, conversationID: instB.conversationID)

        let paneA = PaneState(
            paneId: instA.paneID, sessionName: "work", tmuxWindowId: "@1", currentPath: instA.workingDirectory,
            isActive: true, windowName: "Tab A",
            agentSession: .init(paneId: instA.paneID, pluginID: "codex", state: .idle, processRuntimeID: instA.processRuntimeID),
            claudeSessionID: instA.conversationID,
            workspaceIdentity: instA.workspacePane
        )
        let paneB = PaneState(
            paneId: instB.paneID, sessionName: "work", tmuxWindowId: "@2", currentPath: instB.workingDirectory,
            isActive: false, windowName: "Tab B",
            agentSession: .init(paneId: instB.paneID, pluginID: "codex", state: .idle, processRuntimeID: instB.processRuntimeID),
            claudeSessionID: instB.conversationID,
            workspaceIdentity: instB.workspacePane
        )
        let identityA = try AgentSessionIdentity(source: #require(AgentForkSource(pane: paneA)), processID: "\(instA.processID)", runtimeID: instA.processRuntimeID)
        let identityB = try AgentSessionIdentity(source: #require(AgentForkSource(pane: paneB)), processID: "\(instB.processID)", runtimeID: instB.processRuntimeID)
        let bindingA = CodexNativeChatBinding(
            runtimeID: instA.processRuntimeID, serverPID: 2_001, serverRuntimeID: "sr-a", socketPath: "/tmp/sa",
            conversationID: instA.conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: fullCaps
        )
        let bindingB = CodexNativeChatBinding(
            runtimeID: instB.processRuntimeID, serverPID: 2_002, serverRuntimeID: "sr-b", socketPath: "/tmp/sb",
            conversationID: instB.conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: fullCaps
        )
        let sep = String(PaneInfo.fieldSeparator)
        let rowA = makeRow(instance: instA, windowID: "@1", windowName: "Tab A")
        let rowB = makeRow(instance: instB, windowID: "@2", windowName: "Tab B")
        let png = try makePNG()
        let stagedPaths = try await AgentChatAttachmentStore.liveValue.stage([
            .init(name: "Image.png", data: png),
            .init(name: "notes.txt", data: Data("plain".utf8)),
        ])
        let stagedDir = URL(fileURLWithPath: stagedPaths[0]).deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: stagedDir) }
        let imagePath = stagedPaths[0]
        let txtPath = stagedPaths[1]

        let unreferencedPaths = try await AgentChatAttachmentStore.liveValue.stage([.init(name: "secret.png", data: png)])
        let unreferencedDir = URL(fileURLWithPath: unreferencedPaths[0]).deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: unreferencedDir) }
        let unreferencedPath = unreferencedPaths[0]

        let messageAID = UUID()
        try await f.interaction.sendChat(id: messageAID, instance: instA, text: "Check image\n\n<\(imagePath)> <\(txtPath)>", followUp: false)
        // Confirmed product decision: another conversation on the same Host that legitimately references
        // the staged temp image in its own authorized message text can preview it.
        let messageBID = UUID()
        try await f.interaction.sendChat(id: messageBID, instance: instB, text: "Cross-session ref\n\n<\(imagePath)>", followUp: false)

        // Also seed a completed native Codex JSONL turn (not in the pending ledger) in Tab A.
        let codexRoot = root.appendingPathComponent("codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        let rolloutA = codexRoot.appendingPathComponent("rollout-\(instA.conversationID).jsonl")
        let rolloutLines: [[String: Any]] = [
            ["type": "session_meta", "timestamp": "2026-12-25T10:00:00Z", "payload": ["id": instA.conversationID, "cwd": instA.workingDirectory]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Historical TUI turn\n\n<\(imagePath)>"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Looked at your screenshot."]]]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1"]],
        ]
        let rolloutData = try rolloutLines.map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
        try rolloutData.write(to: rolloutA)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentChatAttachmentStore.self] = .liveValue
            $0[AgentForkHistoryClient.self].locate = { sessionID, _, _ in
                if sessionID == instA.conversationID {
                    return .init(root: codexRoot.path, filePath: rolloutA.path)
                }
                throw CocoaError(.fileReadNoSuchFile)
            }
            $0[AgentSessionIdentityClient.self].load = { paneID in
                if paneID == instA.paneID {
                    return identityA
                }
                if paneID == instB.paneID {
                    return identityB
                }
                return nil
            }
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in
                if pid == "\(instA.processID)" {
                    return instA.processRuntimeID
                }
                if pid == "\(instB.processID)" {
                    return instB.processRuntimeID
                }
                return nil
            }
            $0[AgentSessionIdentityClient.self].codexSessionID = { pid, _ in
                if pid == "\(instA.processID)" {
                    return instA.conversationID
                }
                if pid == "\(instB.processID)" {
                    return instB.conversationID
                }
                return nil
            }
            $0[AgentSessionIdentityClient.self].codexOwnsSession = { pid, _, id in
                (pid == "\(instA.processID)" && id == instA.conversationID)
                    || (pid == "\(instB.processID)" && id == instB.conversationID)
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/codex", arguments: [], version: "codex-cli 0.179.1")
            }
            $0[CodexNativeChatClient.self].binding = { pid, _ in
                if pid == instA.processID {
                    return bindingA
                }
                if pid == instB.processID {
                    return bindingB
                }
                return nil
            }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { pid, _ in
                if pid == instA.processID {
                    return bindingA
                }
                if pid == instB.processID {
                    return bindingB
                }
                return nil
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    let psOut = "50 1 zsh\n\(instA.processID) 50 codex\n51 1 zsh\n\(instB.processID) 51 codex\n"
                    return .init(exitCode: 0, stdout: Data(psOut.utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    let panes = "\(instA.paneID)\(sep)50\(sep)\(instA.workingDirectory)\n\(instB.paneID)\(sep)51\(sep)\(instB.workingDirectory)\n"
                    return .init(exitCode: 0, stdout: Data(panes.utf8), stderr: Data())
                }
                if args.contains("display-message") {
                    let targetIdx = args.firstIndex(of: "-t").map { args.index(after: $0) }
                    let targetPane = targetIdx.flatMap { $0 < args.endIndex ? args[$0] : nil }
                    let row = targetPane == instB.paneID ? rowB : rowA
                    return .init(exitCode: 0, stdout: Data((row + "\n").utf8), stderr: Data())
                }
                if args.contains("list-panes") {
                    return .init(exitCode: 0, stdout: Data("\(rowA)\n\(rowB)\n".utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let host = AppCoordinator(settings: settings)
            let registry = PluginRegistry()
            try await registry.enable(
                "codex",
                host: MockPluginHost(),
                env: .init(
                    pluginRoot: root,
                    stateDir: root,
                    appVersion: "test",
                    settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)),
                    marketplaceSource: root
                )
            )
            defer { Task { await registry.disable("codex") } }
            host.pluginRegistry = registry
            host.agentRuntimeCatalog = f.catalog
            host.agentMessages = f.interaction
            host.windowManager.setPaneStatesForPreview([paneA, paneB])
            await host.windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: registry.processNamesByPlugin,
                refreshSnapshot: true
            )

            // 1. Snapshot advertises supportsStagedAttachmentPreview == true and includes the native historical turn.
            let snapshotResponse = try await host.handleAgentChat(.init(.snapshot(endingBefore: nil), target: targetA, expectedHostID: f.hostID, expectedInstance: instA))
            #expect(snapshotResponse.snapshot?.supportsStagedAttachmentPreview == true)
            let nativeMessage = try #require(snapshotResponse.snapshot?.messages.first(where: { $0.text.contains("Historical TUI turn") }))

            // 2. Authorized image in Tab A returns exact PNG bytes (both native history turn and pending ledger turn).
            let okNative = try await host.handleAgentChat(.init(.stagedAttachment(messageID: nativeMessage.id, path: imagePath), target: targetA, expectedHostID: f.hostID, expectedInstance: instA))
            #expect(okNative.stagedAttachmentData == png)
            let okA = try await host.handleAgentChat(.init(.stagedAttachment(messageID: messageAID, path: imagePath), target: targetA, expectedHostID: f.hostID, expectedInstance: instA))
            #expect(okA.stagedAttachmentData == png)

            // 3. Same-Host cross-conversation legitimate reference in Tab B succeeds.
            let okB = try await host.handleAgentChat(.init(.stagedAttachment(messageID: messageBID, path: imagePath), target: targetB, expectedHostID: f.hostID, expectedInstance: instB))
            #expect(okB.stagedAttachmentData == png)

            // 4. Unreferenced staged image in Tab A returns nil.
            let deniedUnreferenced = try await host.handleAgentChat(.init(.stagedAttachment(messageID: messageAID, path: unreferencedPath), target: targetA, expectedHostID: f.hostID, expectedInstance: instA))
            #expect(deniedUnreferenced.stagedAttachmentData == nil)

            // 5. Non-image staged file returns nil.
            let deniedNonImage = try await host.handleAgentChat(.init(.stagedAttachment(messageID: messageAID, path: txtPath), target: targetA, expectedHostID: f.hostID, expectedInstance: instA))
            #expect(deniedNonImage.stagedAttachmentData == nil)

            // 6. Oversized encrypted frame silently trims stagedAttachmentData to nil without failing the command.
            let oversizedPayload = Data(repeating: 0x42, count: RelayPayloadLimits.maxWebSocketFrameBytes)
            try await withDependencies {
                $0[AgentChatAttachmentStore.self].readPreview = { _ in oversizedPayload }
            } operation: {
                let trimmed = try await host.handleAgentChat(.init(.stagedAttachment(messageID: messageAID, path: imagePath), target: targetA, expectedHostID: f.hostID, expectedInstance: instA))
                #expect(trimmed.stagedAttachmentData == nil)
            }

            // 7. After Host cleans up temp dir (simulating restart sweep), read silently returns nil.
            try FileManager.default.removeItem(at: stagedDir)
            let expired = try await host.handleAgentChat(.init(.stagedAttachment(messageID: messageAID, path: imagePath), target: targetA, expectedHostID: f.hostID, expectedInstance: instA))
            #expect(expired.stagedAttachmentData == nil)
        }
    }

    @Test("OrbieChat advertises stagedAttachmentPreview capability, serves authorized saved/native previews, and trims oversized frames")
    func orbieChatStagedAttachmentHostFlow() async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        defer { Task { try? await f.cleanup() } }
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let creationID = try #require(service.record?.creation?.id)
        let instance = try #require(service.instance)

        let png = try makePNG()
        let stagedPaths = try await AgentChatAttachmentStore.liveValue.stage([.init(name: "shot.png", data: png)])
        let stagedDir = URL(fileURLWithPath: stagedPaths[0]).deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: stagedDir) }
        let imagePath = stagedPaths[0]

        let messageID = UUID()
        try await service.send(text: "Orbie look\n\n<\(imagePath)>", id: messageID, expected: instance)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentChatAttachmentStore.self] = .liveValue
        } operation: {
            let host = AppCoordinator()
            host.agentRuntimeCatalog = f.catalog
            host.agentMessages = f.interaction
            host.orbie = service

            // Negotiated snapshot advertises .stagedAttachmentPreview.
            let snapshotResponse = try await host.handleOrbieChat(.init(
                .snapshot(conversationID: "orbie", endingAt: nil),
                expectedHostID: f.hostID,
                expectedCreationID: creationID,
                expectedInstance: instance,
                chatProtocol: AgentChatWire.version
            ))
            #expect(snapshotResponse.snapshot?.supports(.stagedAttachmentPreview) == true)

            // Saved history read succeeds.
            let savedResponse = try await host.handleOrbieChat(.init(
                .chat(conversationID: "orbie", .stagedAttachment(messageID: messageID, path: imagePath)),
                expectedHostID: f.hostID,
                expectedCreationID: creationID,
                chatProtocol: AgentChatWire.version,
                historySource: .saved
            ))
            #expect(savedResponse.stagedAttachmentData == png)

            // Native history read succeeds.
            let nativeResponse = try await host.handleOrbieChat(.init(
                .chat(conversationID: "orbie", .stagedAttachment(messageID: messageID, path: imagePath)),
                expectedHostID: f.hostID,
                expectedCreationID: creationID,
                chatProtocol: AgentChatWire.version,
                historySource: .native
            ))
            #expect(nativeResponse.stagedAttachmentData == png)

            // Unreferenced path is rejected cleanly.
            let bogusPath = stagedDir.appendingPathComponent("99-other.png").path
            let denied = try await host.handleOrbieChat(.init(
                .chat(conversationID: "orbie", .stagedAttachment(messageID: messageID, path: bogusPath)),
                expectedHostID: f.hostID,
                expectedCreationID: creationID,
                chatProtocol: AgentChatWire.version,
                historySource: .saved
            ))
            #expect(denied.stagedAttachmentData == nil)

            // Oversized encrypted frame silently trims stagedAttachmentData to nil.
            let oversizedPayload = Data(repeating: 0x42, count: RelayPayloadLimits.maxWebSocketFrameBytes)
            try await withDependencies {
                $0[AgentChatAttachmentStore.self].readPreview = { _ in oversizedPayload }
            } operation: {
                let trimmed = try await host.handleOrbieChat(.init(
                    .chat(conversationID: "orbie", .stagedAttachment(messageID: messageID, path: imagePath)),
                    expectedHostID: f.hostID,
                    expectedCreationID: creationID,
                    chatProtocol: AgentChatWire.version,
                    historySource: .saved
                ))
                #expect(trimmed.stagedAttachmentData == nil)
            }

            // P2-9: Mid-read Agent working directory / binding change on .native rejects returning stale bytes.
            let nativeStarted = AsyncStream<Void>.makeStream()
            let nativeRelease = AsyncStream<Void>.makeStream()
            try await withDependencies {
                $0[AgentChatAttachmentStore.self].readPreview = { _ in
                    nativeStarted.continuation.yield(())
                    for await _ in nativeRelease.stream {
                        break
                    }
                    return png
                }
            } operation: {
                let readTask = Task {
                    try await host.handleOrbieChat(.init(
                        .chat(conversationID: "orbie", .stagedAttachment(messageID: messageID, path: imagePath)),
                        expectedHostID: f.hostID,
                        expectedCreationID: creationID,
                        expectedInstance: instance,
                        chatProtocol: AgentChatWire.version,
                        historySource: .native
                    ))
                }
                for await _ in nativeStarted.stream {
                    break
                }
                f.observations[0].workingDirectory = "/mutated-orbie-dir"
                nativeRelease.continuation.yield(())
                nativeRelease.continuation.finish()
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await readTask.value
                }
            }

            // P2-9: Mid-read binding reset on .saved refuses returning stale bytes.
            let savedStarted = AsyncStream<Void>.makeStream()
            let savedRelease = AsyncStream<Void>.makeStream()
            try await withDependencies {
                $0[AgentChatAttachmentStore.self].readPreview = { _ in
                    savedStarted.continuation.yield(())
                    for await _ in savedRelease.stream {
                        break
                    }
                    return png
                }
            } operation: {
                let readTask = Task {
                    try await host.handleOrbieChat(.init(
                        .chat(conversationID: "orbie", .stagedAttachment(messageID: messageID, path: imagePath)),
                        expectedHostID: f.hostID,
                        expectedCreationID: creationID,
                        chatProtocol: AgentChatWire.version,
                        historySource: .saved
                    ))
                }
                for await _ in savedStarted.stream {
                    break
                }
                await service.resetBinding()
                savedRelease.continuation.yield(())
                savedRelease.continuation.finish()
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await readTask.value
                }
            }
        }
    }

    @Test("Plain non-Bot Orbiter with creationID serves authorized .saved and .native previews via record(forChatID:) (P2-9)")
    func plainOrbiterStagedAttachmentPreviewsSucceedAndRejectCreationMismatch() async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        defer { Task { try? await f.cleanup() } }
        let orbie = await f.orbie()
        try await orbie.create(pluginID: "codex", providerID: nil)
        let orbiters = await f.orbiters()
        orbiters.draft = .init(title: "Worker", goal: "Inspect screenshot", directory: f.root.path)
        let orbiterID = try await orbiters.create(pluginID: "codex", providerID: nil)
        let orbiterRecord = try #require(orbiters.record(forChatID: orbiterID))
        let orbiterCreationID = try #require(orbiterRecord.creation?.id)
        let orbiterInstance = try #require(orbiters.currentInstance(orbiterRecord))
        // Confirm this is a plain non-Bot Orbiter absent from `orbiters.contacts`.
        #expect(orbiterRecord.bot == nil && orbiters.contacts.isEmpty)

        let png = try makePNG()
        let stagedPaths = try await AgentChatAttachmentStore.liveValue.stage([.init(name: "worker.png", data: png)])
        let stagedDir = URL(fileURLWithPath: stagedPaths[0]).deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: stagedDir) }
        let imagePath = stagedPaths[0]

        let messageID = UUID()
        try await orbiters.send(
            orbiterID,
            text: "Worker look\n\n<\(imagePath)>",
            messageID: messageID,
            expected: orbiterInstance,
            expectedCreationID: orbiterCreationID
        )

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentChatAttachmentStore.self] = .liveValue
        } operation: {
            let host = AppCoordinator()
            host.agentRuntimeCatalog = f.catalog
            host.agentMessages = f.interaction
            host.orbie = orbie
            host.orbiters = orbiters

            let saved = try await host.handleOrbieChat(.init(
                .chat(conversationID: orbiterID, .stagedAttachment(messageID: messageID, path: imagePath)),
                expectedHostID: f.hostID,
                expectedCreationID: orbiterCreationID,
                chatProtocol: AgentChatWire.version,
                historySource: .saved
            ))
            #expect(saved.stagedAttachmentData == png)

            let native = try await host.handleOrbieChat(.init(
                .chat(conversationID: orbiterID, .stagedAttachment(messageID: messageID, path: imagePath)),
                expectedHostID: f.hostID,
                expectedCreationID: orbiterCreationID,
                expectedInstance: orbiterInstance,
                chatProtocol: AgentChatWire.version,
                historySource: .native
            ))
            #expect(native.stagedAttachmentData == png)

            // Mismatched expectedCreationID is still rejected.
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await host.handleOrbieChat(.init(
                    .chat(conversationID: orbiterID, .stagedAttachment(messageID: messageID, path: imagePath)),
                    expectedHostID: f.hostID,
                    expectedCreationID: UUID(),
                    chatProtocol: AgentChatWire.version,
                    historySource: .saved
                ))
            }

            // Mid-read directory change on the plain Orbiter rejects returning stale bytes.
            let midReadStarted = AsyncStream<Void>.makeStream()
            let midReadRelease = AsyncStream<Void>.makeStream()
            try await withDependencies {
                $0[AgentChatAttachmentStore.self].readPreview = { _ in
                    midReadStarted.continuation.yield(())
                    for await _ in midReadRelease.stream {
                        break
                    }
                    return png
                }
            } operation: {
                let readTask = Task {
                    try await host.handleOrbieChat(.init(
                        .chat(conversationID: orbiterID, .stagedAttachment(messageID: messageID, path: imagePath)),
                        expectedHostID: f.hostID,
                        expectedCreationID: orbiterCreationID,
                        expectedInstance: orbiterInstance,
                        chatProtocol: AgentChatWire.version,
                        historySource: .native
                    ))
                }
                for await _ in midReadStarted.stream {
                    break
                }
                let index = try #require(f.observations.firstIndex(where: { $0.workspacePane == orbiterInstance.workspacePane }))
                f.observations[index].workingDirectory = "/mutated-worker-dir"
                midReadRelease.continuation.yield(())
                midReadRelease.continuation.finish()
                await #expect(throws: AgentWorkflowError.self) {
                    _ = try await readTask.value
                }
            }
        }
    }

    @Test("AgentChat re-checks live target authorization after async readPreview completes (P2-9)")
    func agentChatRejectsStaleBytesWhenBindingChangesMidRead() async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        defer { Task { try? await f.cleanup() } }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agent-chat-p2-9-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        _ = try f.create(UUID(), pluginID: "codex", title: "Tab A", directory: "/fixture-a")
        let instances = try await f.catalog.snapshot(refresh: true)
        let instA = try #require(instances.first(where: { $0.workingDirectory == "/fixture-a" }))
        let targetA = AgentChatTarget(workspacePane: instA.workspacePane, pluginID: instA.pluginID, conversationID: instA.conversationID)

        let paneA = PaneState(
            paneId: instA.paneID, sessionName: "work", tmuxWindowId: "@1", currentPath: instA.workingDirectory,
            isActive: true, windowName: "Tab A",
            agentSession: .init(paneId: instA.paneID, pluginID: "codex", state: .idle, processRuntimeID: instA.processRuntimeID),
            claudeSessionID: instA.conversationID,
            workspaceIdentity: instA.workspacePane
        )
        let identityA = try AgentSessionIdentity(source: #require(AgentForkSource(pane: paneA)), processID: "\(instA.processID)", runtimeID: instA.processRuntimeID)
        let bindingA = CodexNativeChatBinding(
            runtimeID: instA.processRuntimeID, serverPID: 2_001, serverRuntimeID: "sr-a", socketPath: "/tmp/sa",
            conversationID: instA.conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: fullCaps
        )
        let sep = String(PaneInfo.fieldSeparator)
        let rowA = makeRow(instance: instA, windowID: "@1", windowName: "Tab A")
        let png = try makePNG()
        let stagedPaths = try await AgentChatAttachmentStore.liveValue.stage([.init(name: "Image.png", data: png)])
        let stagedDir = URL(fileURLWithPath: stagedPaths[0]).deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: stagedDir) }
        let imagePath = stagedPaths[0]

        let messageAID = UUID()
        try await f.interaction.sendChat(id: messageAID, instance: instA, text: "Check\n\n<\(imagePath)>", followUp: false)

        let readStarted = AsyncStream<Void>.makeStream()
        let readRelease = AsyncStream<Void>.makeStream()

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentForkHistoryClient.self].locate = { _, _, _ in throw CocoaError(.fileReadNoSuchFile) }
            $0[AgentSessionIdentityClient.self].load = { paneID in
                paneID == instA.paneID ? identityA : nil
            }
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in
                pid == "\(instA.processID)" ? instA.processRuntimeID : nil
            }
            $0[AgentSessionIdentityClient.self].codexSessionID = { pid, _ in
                pid == "\(instA.processID)" ? instA.conversationID : nil
            }
            $0[AgentSessionIdentityClient.self].codexOwnsSession = { pid, _, id in
                pid == "\(instA.processID)" && id == instA.conversationID
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/codex", arguments: [], version: "codex-cli 0.179.1")
            }
            $0[CodexNativeChatClient.self].binding = { pid, _ in
                pid == instA.processID ? bindingA : nil
            }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { pid, _ in
                pid == instA.processID ? bindingA : nil
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("50 1 zsh\n\(instA.processID) 50 codex\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("\(instA.paneID)\(sep)50\(sep)\(instA.workingDirectory)\n".utf8), stderr: Data())
                }
                if args.contains("display-message") || args.contains("list-panes") {
                    return .init(exitCode: 0, stdout: Data((rowA + "\n").utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[AgentChatAttachmentStore.self].readPreview = { _ in
                readStarted.continuation.yield(())
                for await _ in readRelease.stream {
                    break
                }
                return png
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let host = AppCoordinator(settings: settings)
            let registry = PluginRegistry()
            try await registry.enable(
                "codex",
                host: MockPluginHost(),
                env: .init(
                    pluginRoot: root,
                    stateDir: root,
                    appVersion: "test",
                    settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)),
                    marketplaceSource: root
                )
            )
            defer { Task { await registry.disable("codex") } }
            host.pluginRegistry = registry
            host.agentRuntimeCatalog = f.catalog
            host.agentMessages = f.interaction
            host.windowManager.setPaneStatesForPreview([paneA])
            await host.windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: registry.processNamesByPlugin,
                refreshSnapshot: true
            )

            let readTask = Task {
                try await host.handleAgentChat(.init(
                    .stagedAttachment(messageID: messageAID, path: imagePath),
                    target: targetA,
                    expectedHostID: f.hostID,
                    expectedInstance: instA
                ))
            }
            for await _ in readStarted.stream {
                break
            }
            // Mutate pane conversation mid-read so post-read authorization re-check rejects returning stale bytes.
            var switched = paneA
            switched.claudeSessionID = UUID().uuidString
            host.windowManager.setPaneStatesForPreview([switched])
            readRelease.continuation.yield(())
            readRelease.continuation.finish()

            await #expect(throws: AgentWorkflowError.self) {
                _ = try await readTask.value
            }
        }
    }
}

import CtrlxServerWorkflowsTestSupport
import AntigravityPluginCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentStartupFolderTrustTests {
    private func menu(_ directory: String) -> AgentWorkflowTerminalCapture {
        let ansi = """

        \u{1b}[1m  Folder access\u{1b}[0m
          \u{1b}[2m\(directory)\u{1b}[0m

          Trust this folder? Codex can read, edit, and run files here, subject to your permission settings. Folder settings can run code automatically, even without a model request. Continue only if you trust these
          files. Your trust decision will be saved.

        \u{1b}[1m\u{1b}[48;2;164;205;251m› 1. Trust and continue\u{1b}[0m
          2. Back to Agent Command Center

          \u{1b}[1menter\u{1b}[0m continue · esc back · ⌃c quit
        """
        return .init(ansi: ansi + String(repeating: "\n", count: 42), width: 212, height: 52, cursorX: 1, cursorY: 48, cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: "bash")
    }

    @Test(arguments: [
        "original", "starting", "unauthorized", "orbiter", "disabled", "newer", "other-pane", "other-directory",
        "redirected", "shared", "became-shared", "became-disabled", "other-resume", "other-conversation", "original-conflict", "unrelated-runtime", "changed-screen", "human-input",
    ])
    func onlyOriginalOrbieResumeCanConfirmTheManagedFolder(kind: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let store = OrbieStore(paths: f.paths, hostID: f.hostID)
        let directory = try await store.prepareDirectory()
        let workingDirectory = kind == "other-directory" ? f.root.path : directory
        let id = UUID(), messageID = UUID()
        let pane = try f.create(id, pluginID: "codex", title: "Orbie", directory: workingDirectory)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        f.observations[0].processID += 1
        f.observations[0].processRuntimeID = "resumed"
        let current = try #require(try await f.catalog.snapshot(refresh: true).first)
        let binding = try #require(AgentProcessBinding(paneID: original.paneID, workspacePane: pane, detected: .init(path: workingDirectory, pluginID: "codex", processIDs: [String(current.processID)]), runtimeID: { _ in current.processRuntimeID }))
        var record = OrbieRecord(hostID: f.hostID)
        record.enabled = kind != "disabled"
        record.creation = .init(id: id, pluginID: "codex", providerID: nil, directory: workingDirectory, pane: pane)
        record.binding = original
        record.messageIDs = kind == "orbiter" ? [] : [messageID]
        if kind == "newer" {
            record.messageIDs.append(UUID())
        }
        if kind == "other-pane" {
            record.creation?.pane?.paneID = UUID()
        }
        if kind == "starting" || kind == "other-conversation" {
            record.binding = current
            record.binding?.conversationID = kind == "starting" ? "" : UUID().uuidString
        }
        if kind == "original-conflict" {
            record.binding?.conversationID = UUID().uuidString
        }
        if kind == "unrelated-runtime" {
            f.observations[0].processRuntimeID = "another"
            var unrelated = try #require(try await f.catalog.snapshot(refresh: true).first)
            unrelated.conversationID = ""
            record.binding = unrelated
        }
        if kind == "redirected" {
            let moved = f.root.appendingPathComponent("other")
            try FileManager.default.moveItem(at: f.paths.orbieDirectory, to: moved)
            try FileManager.default.createSymbolicLink(at: f.paths.orbieDirectory, withDestinationURL: moved)
        }
        if kind == "shared" {
            try FileManager.default.setAttributes([.posixPermissions: 0o770], ofItemAtPath: directory)
        }
        try await store.save(record)
        let claim = f.gate.claim(paneID: original.paneID)
        let captures = LockIsolated(0), sends = LockIsolated(0)
        let authorize: AgentPromptAction.AuthorizeFolder = { process in
            try await store.authorizesFolderTrust(messageID: messageID, original: original, process: process)
        }
        let action: AgentPromptAction? = try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { pid, runtime in
                #expect(pid == binding.processID && runtime == binding.runtimeID)
                return .init(executable: "/bin/codex", arguments: ["resume", kind == "other-resume" ? UUID().uuidString : original.conversationID, "-C", workingDirectory])
            }
        } operation: {
            do {
                return try await AgentPromptAction.handleIfPresent(
                    original: original, provider: CodexPluginCore(), pending: [.trustFolder], authorizeFolder: kind == "unauthorized" ? nil : authorize,
                    gate: f.gate, claim: claim, validate: { }, capture: {
                        captures.withValue { $0 += 1 }
                        if kind == "human-input", captures.value == 1 {
                            try await f.gate.human(paneID: original.paneID) { }
                        }
                        if captures.value == 2, kind == "became-shared" {
                            try FileManager.default.setAttributes([.posixPermissions: 0o770], ofItemAtPath: directory)
                        }
                        if captures.value == 2, kind == "became-disabled" {
                            var record = try await store.load()
                            record.enabled = false
                            try await store.save(record)
                        }
                        let changed = kind == "changed-screen" && captures.value > 1
                        return .init(binding: binding, directory: workingDirectory, terminal: menu(changed ? "/other" : workingDirectory))
                    }, send: { action, _, claim, _ in
                        #expect(action == .trustFolder)
                        try f.gate.perform(claim) { sends.withValue { $0 += 1 } }
                    }
                )
            } catch is AgentWorkflowError where kind == "human-input" {
                #expect(captures.value == 1)
                return nil
            }
        }
        let expected = ["original", "starting"].contains(kind)
        #expect(action == (expected ? .trustFolder : nil))
        #expect(sends.value == (expected ? 1 : 0))
        try await f.cleanup()
    }

    @Test(arguments: [
        "original", "other-failure", "unaccepted", "other-source", "other-resume", "other-prompt",
        "replaced", "symlink", "shared", "became-shared", "paused", "writable-acl", "added-acl", "read-only-acl", "owner-acl",
    ])
    func workflowTrustRequiresTheSameFailedTurnAndProject(kind: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let project = f.root.appendingPathComponent("sample project")
        let files = FileManager.default
        try files.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        func grant(_ rule: String) async throws {
            let result = try await withDependencies {
                $0.continuousClock = ContinuousClock()
            } operation: {
                try await ProcessRunner.liveValue.run("/bin/chmod", ["+a", rule, project.path], nil, 5)
            }
            try #require(result.isSuccess)
            let mode = try files.attributesOfItem(atPath: project.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o755)
        }
        switch kind {
        case "writable-acl": try await grant("everyone allow add_file,add_subdirectory")
        case "read-only-acl": try await grant("everyone allow list,search")
        case "owner-acl": try await grant("\(NSUserName()) allow add_file")
        case "added-acl": try await grant("everyone allow list")
        default: break
        }
        let pane = try f.create(UUID(), pluginID: "codex", title: "Development", directory: project.path)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: original.paneID, sessionName: "Projects", tmuxWindowId: "@0", currentPath: project.path,
            agentSession: .init(paneId: original.paneID, pluginID: "codex"),
            claudeSessionID: kind == "other-source" ? UUID().uuidString : original.conversationID, workspaceIdentity: pane
        )))
        let id = UUID()
        let delivery = AgentWorkflowDelivery(runID: UUID(), round: 1, invocationID: id, toAgentID: original.id, sources: [], input: .init(text: "Task"))
        var call = AgentWorkflowInvocation(id: id, nodeID: UUID(), round: 1, delivery: delivery, createdAt: Date())
        call.instance = original
        call.status = .failed
        call.nativeTurnID = kind == "unaccepted" ? nil : "turn"
        call.issue = kind == "other-failure" ? "Network unavailable" : "Your access token could not be refreshed. Please log out and sign in again."
        let paused = LockIsolated(false)
        let authorize = await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            await AgentWorkflowAutoResume.folderAuthorization(for: call, original: original, source: source)
        }
        #expect((authorize == nil) == ["other-failure", "unaccepted", "other-source", "writable-acl"].contains(kind))

        if kind == "replaced" || kind == "symlink" {
            let moved = f.root.appendingPathComponent("previous")
            try files.moveItem(at: project, to: moved)
            if kind == "symlink" {
                try files.createSymbolicLink(at: project, withDestinationURL: moved)
            } else {
                try files.createDirectory(at: project, withIntermediateDirectories: false)
            }
        } else if kind == "shared" {
            try files.setAttributes([.posixPermissions: 0o777], ofItemAtPath: project.path)
        } else if kind == "added-acl" {
            try await grant("everyone allow add_subdirectory")
        }
        f.observations[0].processID += 1
        f.observations[0].processRuntimeID = "resumed"
        let current = try #require(try await f.catalog.snapshot(refresh: true).first)
        let process = try #require(AgentProcessBinding(paneID: current.paneID, workspacePane: pane, detected: .init(path: project.path, pluginID: "codex", processIDs: [String(current.processID)]), runtimeID: { _ in current.processRuntimeID }))
        let gate = f.gate, claim = gate.claim(paneID: current.paneID)
        let screen = menu(kind == "other-prompt" ? f.root.path : project.path)
        let sends = LockIsolated(0), captures = LockIsolated(0)
        let expected = ["original", "read-only-acl", "owner-acl"].contains(kind)
        try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/codex", arguments: ["resume", kind == "other-resume" ? UUID().uuidString : original.conversationID, "-C", project.path, "--no-daemon"])
            }
        } operation: {
            do {
                let action = try await AgentPromptAction.handleIfPresent(
                    original: original, provider: CodexPluginCore(), pending: [.skipUpdate, .trustFolder],
                    authorizeFolder: { process in
                        if kind == "paused" {
                            paused.setValue(true)
                        }
                        return try await authorize?(process) == true
                    },
                    gate: gate, claim: claim, validate: {
                        if paused.value {
                            throw CancellationError()
                        }
                    },
                    capture: {
                        captures.withValue { $0 += 1 }
                        if captures.value == 2, kind == "became-shared" {
                            try files.setAttributes([.posixPermissions: 0o770], ofItemAtPath: project.path)
                        }
                        return .init(binding: process, directory: project.path, terminal: screen)
                    },
                    send: { action, _, claim, _ in
                        #expect(action == .trustFolder)
                        try gate.perform(claim) { sends.withValue { $0 += 1 } }
                    }
                )
                #expect(action == (expected ? .trustFolder : nil))
                #expect(kind != "paused")
            } catch is CancellationError where kind == "paused" {
                #expect(paused.value)
            }
        }
        #expect(sends.value == (expected ? 1 : 0))
        try await f.cleanup()
    }

    @Test(arguments: [false, true])
    func firstMessageCanResumeWithoutPanelRefresh(refreshAfterReceipt: Bool) async throws {
        let f = try await AgentInteractionTestSupport()
        f.newConversationHasIdentity = false
        let orbie = await f.orbie()
        try await orbie.create(pluginID: "codex", providerID: nil)
        try await orbie.send(text: "First message", id: UUID())
        var receipt = try #require(orbie.messages.first)
        #expect(receipt.instance.conversationID.isEmpty)
        let conversationID = UUID().uuidString
        f.observations[0].conversationID = conversationID
        receipt.instance.conversationID = conversationID
        try await f.complete(receipt, answer: "Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again.", failure: true)
        if refreshAfterReceipt {
            await orbie.refresh()
        }
        let message = try #require(try await f.interaction.store.message(receipt.id))
        let original = message.instance
        let store = OrbieStore(paths: f.paths, hostID: f.hostID)
        let record = try await store.load()
        #expect(original.conversationID == conversationID)
        #expect(record.binding?.conversationID == (refreshAfterReceipt ? conversationID : ""))
        #expect(AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: record, orbiters: .init(hostID: f.hostID)))

        let gate = f.gate, claim = gate.claim(paneID: original.paneID)
        f.observations[0].processID += 1
        f.observations[0].processRuntimeID = "resumed"
        let current = try #require(try await f.catalog.snapshot(refresh: true).first)
        let directory = original.workingDirectory
        let process = try #require(AgentProcessBinding(paneID: current.paneID, workspacePane: current.workspacePane, detected: .init(path: directory, pluginID: "codex", processIDs: [String(current.processID)]), runtimeID: { _ in current.processRuntimeID }))
        let screen = menu(directory), confirmations = LockIsolated(0)
        let live = try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/codex", arguments: ["resume", conversationID, "-C", directory])
            }
        } operation: {
            try await AgentMessageAutoResume.waitForReady(original, timeout: .seconds(1), validate: { try gate.validate(claim) }, startupPrompts: [.trustFolder], handleStartup: { pending in
                try await AgentPromptAction.handleIfPresent(original: original, provider: CodexPluginCore(), pending: pending, authorizeFolder: {
                    try await store.authorizesFolderTrust(messageID: message.id, original: original, process: $0)
                }, gate: gate, claim: claim, validate: { try gate.validate(claim) }, capture: {
                    .init(binding: process, directory: directory, terminal: screen)
                }, send: { action, _, claim, _ in
                    #expect(action == .trustFolder)
                    try gate.perform(claim) { confirmations.withValue { $0 += 1 } }
                })
            }, snapshot: { confirmations.value == 1 ? [current] : [] }, inspect: { $0 })
        }
        #expect(confirmations.value == 1)
        try await orbie.send(text: message.text, id: UUID(), expected: live, automaticRetryOf: message.id, inputClaim: claim)
        #expect(f.writes.count == 2 && orbie.messages.last?.retryOf == message.id)
        #expect(orbie.messages.last?.instance.matchesBinding(current) == true)
        try await f.cleanup()
    }

    @Test(arguments: [true, false])
    func startupMenusEachReceiveOneKeyBeforeConversationVerification(updateFirst: Bool) async throws {
        let f = try await AgentInteractionTestSupport()
        _ = try f.create(UUID(), pluginID: "codex", title: "Orbie", directory: f.root.path)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        f.observations[0].processID += 1
        f.observations[0].processRuntimeID = "resumed"
        let current = try #require(try await f.catalog.snapshot(refresh: true).first)
        let order: [AgentPromptAction] = updateFirst ? [.skipUpdate, .trustFolder] : [.trustFolder, .skipUpdate]
        let checks = LockIsolated(0), sent = LockIsolated<[AgentPromptAction]>([])
        let live = try await AgentMessageAutoResume.waitForReady(original, timeout: .seconds(3), validate: { }, startupPrompts: Set(order), handleStartup: { pending in
            let displayed = checks.value < 2 ? order[0] : order[1]
            guard pending.contains(displayed) else { return nil }
            sent.withValue { $0.append(displayed) }
            return displayed
        }, snapshot: {
            checks.withValue { $0 += 1 }
            return checks.value < 4 ? [] : [current]
        }, inspect: { $0 })
        #expect(live.matchesBinding(current))
        #expect(sent.value == order)
        try await f.cleanup()
    }
}

extension AgentStartupFolderTrustTests {
    private struct StartupFixture {
        let message: AgentMessage
        let role: OrbieStore
        let attempts: URL
        let messages: AgentMessageStore

        func host() -> AgentMessageAutoResume {
            AgentMessageAutoResume(file: attempts, store: messages, eligible: { _ in true }, restart: { _, _, _ in
                Issue.record("Host startup must never restart Orbie or replay the message")
            }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        }
    }

    private func makeStartup(_ f: AgentInteractionTestSupport, kind: String) async throws -> StartupFixture {
        let role = OrbieStore(paths: f.paths, hostID: f.hostID)
        let directory = try await role.prepareDirectory()
        let creation = UUID()
        let pane = try f.create(creation, pluginID: "codex", title: "Orbie", directory: directory)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        var message = AgentMessage(instance: original, text: "Do not replay", now: Date(timeIntervalSince1970: 199))
        message.status = .failed
        message.completedAt = Date(timeIntervalSince1970: 200)
        message.nativeEvent = .init(kind: .submitted, nativeTurnID: UUID().uuidString, transcriptPath: "/turn.jsonl", text: "")
        message.issue = "Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again."
        let detail = "The resumed Agent did not become ready. Check its terminal; nothing was retried."
        let retry = UUID()
        message.recovery = .init(retryMessageID: retry, phase: .failed, detail: detail)
        switch kind {
        case "restarting": message.recovery = .init(retryMessageID: retry, phase: .restarting)
        case "resending": message.recovery = .init(retryMessageID: retry, phase: .resending)
        case "interrupted": message.recovery?.phase = .interrupted
        case "different-error": message.issue = "Request timed out."
        case "unknown-timeout": message.recovery?.detail = "Another timeout."
        case "no-receipt": message.nativeEvent = nil
        case "retry": message.retryOf = UUID()
        default: break
        }
        let messages = await f.interaction.store
        try await messages.insert(message)
        let start = kind == "old" ? 190 : (kind == "late" ? 300 : 208)
        f.observations[0].processID += 1
        f.observations[0].processRuntimeID = "\(getuid()):\(f.observations[0].processID):\(start):123456"
        f.observations[0].conversationID = ""
        let current = try #require(try await f.catalog.snapshot(refresh: true).first)
        var record = OrbieRecord(hostID: f.hostID)
        record.creation = .init(id: creation, pluginID: "codex", providerID: nil, directory: directory, pane: pane)
        record.enabled = true
        record.messageIDs = [message.id]
        record.binding = kind == "original" ? original : current
        if kind == "conflict" {
            record.binding?.conversationID = UUID().uuidString
        }
        if kind == "pending" {
            record.pendingMessageID = message.id
        }
        try await role.save(record)
        let file = f.paths.orbieStateRoot.appendingPathComponent("automatic-resume.json")
        let pinnedFolders: [String: [String: Any]]? = await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            let paths = [f.paths.ctrlxRoot.path, f.paths.orbieDirectory.deletingLastPathComponent().path, directory]
            var result: [String: [String: Any]] = [:]
            for path in paths {
                if let identity = await RoomDirectoryClient.liveValue.folderTrustIdentity(path) {
                    result[path] = ["device": identity.device, "inode": identity.inode]
                }
            }
            return result.count == paths.count ? result : nil
        }
        var attempt: [String: Any] = [
            "agentID": ["hostID": original.hostID.uuidString, "paneID": pane.paneID.uuidString],
            "pluginID": "codex", "conversationID": original.conversationID,
            "messageID": message.id.uuidString, "notStarted": kind == "preflight",
        ]
        if kind != "missing-runtime-proof" {
            attempt["originalProcessRuntimeID"] = original.processRuntimeID
        }
        if kind != "missing-directory-proof" {
            attempt["workingDirectory"] = directory
        }
        if kind != "missing-folder-proof", let pinnedFolders {
            attempt["folderIdentities"] = pinnedFolders
        }
        if kind != "missing-launch-token" {
            attempt["launchToken"] = kind == "mismatched-launch-token" ? UUID().uuidString : retry.uuidString
        }
        if kind != "no-intent" {
            try JSONSerialization.data(withJSONObject: kind == "duplicate" ? [attempt, attempt] : [attempt]).write(to: file)
        }
        if kind == "replaced-folder-across-boot" {
            let moved = f.root.appendingPathComponent("moved-orbie")
            try FileManager.default.moveItem(atPath: directory, toPath: moved.path)
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        return StartupFixture(message: message, role: role, attempts: file, messages: messages)
    }

    @Test(arguments: [
        "timeout", "restarting", "resending", "interrupted", "different-error", "unknown-timeout", "no-receipt", "retry",
        "old", "late", "conflict", "pending", "original", "preflight", "no-intent", "duplicate",
        "missing-runtime-proof", "missing-directory-proof", "missing-folder-proof", "replaced-folder-across-boot",
        "missing-launch-token", "mismatched-launch-token", "missing-process-token", "wrong-process-token",
        "replaced", "new-message", "changed-notice", "retry-exists", "cleared-intent", "selected", "manual", "human", "occupied",
    ])
    func startupOnlyFinishesTheOriginalOrbieFolderPrompt(kind: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let test = try await makeStartup(f, kind: kind)
        let expectedToken = try #require(test.message.recovery?.retryMessageID.uuidString)
        let processEnv: [String: String]? = switch kind {
        case "missing-process-token",
             "manual":
            [:]
        case "wrong-process-token":
            [AgentMessageAutoResume.launchTokenEnvKey: UUID().uuidString]
        default:
            [AgentMessageAutoResume.launchTokenEnvKey: expectedToken]
        }
        let host = test.host()
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in processEnv }
        } operation: {
            await host.prepareStartupFolderTrust(orbie: test.role)
        }
        try await test.messages.interruptAutomaticResumes()
        let candidate = await host.takeStartupFolderTrust()
        #expect(await host.takeStartupFolderTrust() == nil)
        let expected = kind == "timeout" || kind == "restarting"
        let original = test.message.instance
        let sends = LockIsolated(0)
        if let candidate {
            var record = try await test.role.load()
            if kind == "new-message" {
                record.messageIDs.append(UUID())
            }
            if kind == "replaced" {
                f.observations[0].processID += 1
                f.observations[0].processRuntimeID = "\(getuid()):102:209:0"
                record.binding = try await f.catalog.snapshot(refresh: true).first
            }
            try await test.role.save(record)
            let current = try #require(record.binding)
            let process = try #require(AgentProcessBinding(
                paneID: current.paneID, workspacePane: current.workspacePane,
                detected: .init(path: current.workingDirectory, pluginID: "codex", processIDs: [String(current.processID)]),
                runtimeID: { _ in current.processRuntimeID }
            ))
            if kind == "retry-exists" {
                let id = try #require(test.message.recovery?.retryMessageID)
                var retry = AgentMessage(id: id, instance: current, text: "Already sent")
                retry.status = .succeeded
                try await test.messages.insert(retry)
            }
            if kind == "changed-notice" {
                try await test.messages.update(test.message.id) { $0.recovery?.phase = .completed }
            }
            if kind == "cleared-intent" {
                try Data("[]".utf8).write(to: test.attempts, options: .atomic)
            }
            let gate = f.gate
            if kind == "human" {
                try await gate.human(paneID: original.paneID) { }
            }
            let claim = gate.claim(paneID: original.paneID)
            f.workflowOccupied = kind == "occupied"
            let screen = menu(original.workingDirectory)
            let interaction = try #require(f.interaction)
            let saved = try await test.messages.message(test.message.id)
            try await withDependencies {
                $0[RoomDirectoryClient.self] = .liveValue
                $0[WorkspaceAgentProcessClient.self].environment = { _, _ in processEnv }
                $0[CodexNativeChatClient.self].binding = { _, runtime in
                    .init(
                        runtimeID: runtime,
                        serverPID: 202,
                        serverRuntimeID: "server",
                        socketPath: "/fixture",
                        conversationID: kind == "selected" ? original.conversationID : nil,
                        resumingWithHookBypass: kind != "manual"
                    )
                }
                $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                    .init(executable: "/bin/codex", arguments: ["resume", original.conversationID, "-C", original.workingDirectory])
                }
            } operation: {
                do {
                    _ = try await AgentPromptAction.handleIfPresent(
                        original: original, provider: CodexPluginCore(), pending: [.trustFolder], authorizeFolder: {
                            try await host.claimFolderTrust(for: candidate.message, process: $0, orbie: test.role, startup: candidate)
                        }, gate: gate, claim: claim, validate: {
                            try await candidate.validate(gate: gate, claim: claim, messages: interaction)
                        }, capture: {
                            .init(binding: process, directory: original.workingDirectory, terminal: screen)
                        }, send: { action, _, claim, _ in
                            #expect(action == .trustFolder)
                            try gate.perform(claim) { sends.withValue { $0 += 1 } }
                        }
                    )
                } catch is CancellationError where kind == "human" || kind == "occupied" {
                    #expect(sends.value == 0)
                }
            }
            #expect(try await test.messages.message(test.message.id) == saved)
            if expected {
                let nextBoot = test.host()
                await withDependencies {
                    $0[RoomDirectoryClient.self] = .liveValue
                    $0[WorkspaceAgentProcessClient.self].environment = { _, _ in processEnv }
                } operation: {
                    await nextBoot.prepareStartupFolderTrust(orbie: test.role)
                }
                #expect(await nextBoot.takeStartupFolderTrust() == nil)
                let retry = try #require(saved?.recovery?.retryMessageID)
                #expect(try await test.messages.message(retry) == nil)
            }
        }
        #expect(sends.value == (expected ? 1 : 0))
        #expect(f.writes.isEmpty && f.nativeWrites.isEmpty)
        try await f.cleanup()
    }

    @Test(arguments: ["stable", "resize", "disabled", "shared", "lost-ack"])
    func liveOrbieTrustWaitsForAStableAuthorizedScreen(_ scenario: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let test = try await makeStartup(f, kind: "restarting")
        let resumed = try #require(try await test.role.load().binding)
        let process = try #require(AgentProcessBinding(
            paneID: resumed.paneID, workspacePane: resumed.workspacePane,
            detected: .init(path: resumed.workingDirectory, pluginID: "codex", processIDs: [String(resumed.processID)]),
            runtimeID: { _ in resumed.processRuntimeID }
        ))
        var message = test.message
        message.recovery = nil
        let receipt = message, host = test.host(), gate = f.gate
        let claim = gate.claim(paneID: resumed.paneID)
        let captures = LockIsolated(0), writes = LockIsolated(0)
        let screen = menu(resumed.workingDirectory)
        let promptGuard = AgentResumePromptGuard(onRevoke: { action in
            if action == .trustFolder {
                await host.revokeFolderTrust(for: receipt)
            }
        })
        let expectedToken = try #require(test.message.recovery?.retryMessageID.uuidString)
        try await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [AgentMessageAutoResume.launchTokenEnvKey: expectedToken] }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/codex", arguments: ["resume", receipt.instance.conversationID, "-C", resumed.workingDirectory])
            }
        } operation: {
            var pending: Set<AgentPromptAction> = [.trustFolder]
            for attempt in 0..<3 {
                do {
                    let action = try await promptGuard.handleIfPresent(
                        original: receipt.instance, provider: CodexPluginCore(), pending: pending, authorizeFolder: {
                            try await host.claimFolderTrust(for: receipt, process: $0, orbie: test.role)
                        }, gate: gate, claim: claim, validate: { }, capture: {
                            captures.withValue { $0 += 1 }
                            if captures.value == 2, scenario == "disabled" {
                                var record = try await test.role.load()
                                record.enabled = false
                                try await test.role.save(record)
                            }
                            if captures.value == 2, scenario == "shared" {
                                try FileManager.default.setAttributes([.posixPermissions: 0o770], ofItemAtPath: resumed.workingDirectory)
                            }
                            let terminal = AgentWorkflowTerminalCapture(
                                ansi: screen.ansi, width: scenario == "resize" && captures.value == 2 ? 220 : screen.width,
                                height: screen.height, cursorX: screen.cursorX, cursorY: screen.cursorY,
                                cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: screen.foregroundCommand
                            )
                            return .init(binding: process, directory: resumed.workingDirectory, terminal: terminal)
                        }, send: { action, _, claim, _ in
                            #expect(action == .trustFolder)
                            try gate.perform(claim) { writes.withValue { $0 += 1 } }
                            if scenario == "lost-ack" {
                                throw AgentWorkflowError("Lost acknowledgement")
                            }
                        }
                    )
                    if let action {
                        pending.remove(action)
                    }
                    if attempt == 0, scenario == "resize" {
                        #expect(action == nil && writes.value == 0)
                    }
                } catch is AgentWorkflowError where scenario == "lost-ack" {
                    #expect(writes.value == 1)
                }
            }
        }
        // D4 + R3: resize during re-check permanently revokes trust (including across Host restart).
        #expect(writes.value == (["resize", "disabled", "shared"].contains(scenario) ? 0 : 1))
        let nextBoot = test.host()
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [AgentMessageAutoResume.launchTokenEnvKey: expectedToken] }
        } operation: {
            await nextBoot.prepareStartupFolderTrust(orbie: test.role)
        }
        if writes.value == 1 || scenario == "resize" {
            #expect(await nextBoot.takeStartupFolderTrust() == nil)
        }
        try await f.cleanup()
    }

    @Test("An unacknowledged Enter during live recovery cannot be repeated on Host startup")
    func liveFolderTrustIsConsumedBeforeDispatch() async throws {
        let f = try await AgentInteractionTestSupport()
        let test = try await makeStartup(f, kind: "restarting")
        let resumed = try #require(try await test.role.load().binding)
        let process = try #require(AgentProcessBinding(
            paneID: resumed.paneID, workspacePane: resumed.workspacePane,
            detected: .init(path: resumed.workingDirectory, pluginID: "codex", processIDs: [String(resumed.processID)]),
            runtimeID: { _ in resumed.processRuntimeID }
        ))
        var original = test.message
        original.recovery = nil
        let active = test.host()
        #expect(try await active.claimFolderTrust(for: original, process: process, orbie: test.role))
        #expect(try await active.claimFolderTrust(for: original, process: process, orbie: test.role) == false)
        let nextBoot = test.host()
        let expectedToken = try #require(test.message.recovery?.retryMessageID.uuidString)
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [AgentMessageAutoResume.launchTokenEnvKey: expectedToken] }
        } operation: {
            await nextBoot.prepareStartupFolderTrust(orbie: test.role)
        }
        #expect(await nextBoot.takeStartupFolderTrust() == nil)
        try await f.cleanup()
    }
}

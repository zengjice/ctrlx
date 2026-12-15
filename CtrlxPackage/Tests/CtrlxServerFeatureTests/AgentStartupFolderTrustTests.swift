import CodexPluginCore
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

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
        "original", "starting", "workflow", "orbiter", "disabled", "newer", "other-pane", "other-directory",
        "redirected", "shared", "other-resume", "other-conversation", "original-conflict", "unrelated-runtime", "changed-screen", "human-input",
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
        let authorize: AgentStartupPrompt.AuthorizeFolder = { process in
            try await store.authorizesFolderTrust(messageID: messageID, original: original, process: process)
        }
        let action: AgentStartupPrompt? = try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { pid, runtime in
                #expect(pid == binding.processID && runtime == binding.runtimeID)
                return .init(executable: "/bin/codex", arguments: ["resume", kind == "other-resume" ? UUID().uuidString : original.conversationID, "-C", workingDirectory])
            }
        } operation: {
            do {
                return try await AgentStartupPrompt.handleIfPresent(
                    original: original, provider: CodexPluginCore(), pending: [.trustOrbieFolder], authorizeFolder: kind == "workflow" ? nil : authorize,
                    gate: f.gate, claim: claim, validate: { }, capture: {
                        captures.withValue { $0 += 1 }
                        if kind == "human-input", captures.value == 1 {
                            try await f.gate.human(paneID: original.paneID) { }
                        }
                        let changed = kind == "changed-screen" && captures.value > 1
                        return .init(binding: binding, directory: workingDirectory, terminal: menu(changed ? "/other" : workingDirectory))
                    }, send: { action, _, claim in
                        #expect(action == .trustOrbieFolder)
                        try f.gate.perform(claim) { sends.withValue { $0 += 1 } }
                    }
                )
            } catch is AgentWorkflowError where kind == "human-input" {
                #expect(captures.value == 1)
                return nil
            }
        }
        let expected = ["original", "starting"].contains(kind)
        #expect(action == (expected ? .trustOrbieFolder : nil))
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
            try await AgentMessageAutoResume.waitForReady(original, timeout: .seconds(1), validate: { try gate.validate(claim) }, startupPrompts: [.trustOrbieFolder], handleStartup: { pending in
                try await AgentStartupPrompt.handleIfPresent(original: original, provider: CodexPluginCore(), pending: pending, authorizeFolder: {
                    try await store.authorizesFolderTrust(messageID: message.id, original: original, process: $0)
                }, gate: gate, claim: claim, validate: { try gate.validate(claim) }, capture: {
                    .init(binding: process, directory: directory, terminal: screen)
                }, send: { action, _, claim in
                    #expect(action == .trustOrbieFolder)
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
        let order: [AgentStartupPrompt] = updateFirst ? [.skipUpdate, .trustOrbieFolder] : [.trustOrbieFolder, .skipUpdate]
        let checks = LockIsolated(0), sent = LockIsolated<[AgentStartupPrompt]>([])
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
        let attempt: [String: Any] = [
            "agentID": ["hostID": original.hostID.uuidString, "paneID": pane.paneID.uuidString],
            "pluginID": "codex", "conversationID": original.conversationID,
            "messageID": message.id.uuidString, "notStarted": kind == "preflight",
        ]
        if kind != "no-intent" {
            try JSONSerialization.data(withJSONObject: kind == "duplicate" ? [attempt, attempt] : [attempt]).write(to: file)
        }
        return StartupFixture(message: message, role: role, attempts: file, messages: messages)
    }

    @Test(arguments: [
        "timeout", "restarting", "resending", "interrupted", "different-error", "unknown-timeout", "no-receipt", "retry",
        "old", "late", "conflict", "pending", "original", "preflight", "no-intent", "duplicate",
        "replaced", "new-message", "changed-notice", "retry-exists", "cleared-intent", "selected", "manual", "human", "occupied",
    ])
    func startupOnlyFinishesTheOriginalOrbieFolderPrompt(kind: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let test = try await makeStartup(f, kind: kind)
        let host = test.host()
        await host.prepareStartupFolderTrust(orbie: test.role)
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
                    _ = try await AgentStartupPrompt.handleIfPresent(
                        original: original, provider: CodexPluginCore(), pending: [.trustOrbieFolder], authorizeFolder: {
                            try await host.claimFolderTrust(for: candidate.message, process: $0, orbie: test.role, startup: candidate)
                        }, gate: gate, claim: claim, validate: {
                            try await candidate.validate(gate: gate, claim: claim, messages: interaction)
                        }, capture: {
                            .init(binding: process, directory: original.workingDirectory, terminal: screen)
                        }, send: { action, _, claim in
                            #expect(action == .trustOrbieFolder)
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
                await nextBoot.prepareStartupFolderTrust(orbie: test.role)
                #expect(await nextBoot.takeStartupFolderTrust() == nil)
                let retry = try #require(saved?.recovery?.retryMessageID)
                #expect(try await test.messages.message(retry) == nil)
            }
        }
        #expect(sends.value == (expected ? 1 : 0))
        #expect(f.writes.isEmpty && f.nativeWrites.isEmpty)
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
        await nextBoot.prepareStartupFolderTrust(orbie: test.role)
        #expect(await nextBoot.takeStartupFolderTrust() == nil)
        try await f.cleanup()
    }
}

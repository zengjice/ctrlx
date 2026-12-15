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

import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import ConcurrencyExtras
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentAutoResumeRetryTests {
    private let authError = "Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again."

    @Test(arguments: [false, true], ["success", "startup-race", "manual-restart", "human-input", "newer-message", "lost-reply"])
    func recoveryUpdatesOneNoticeAndRetriesOnce(orbiter: Bool, mode: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let satellites = await f.orbiters()
        let role: String?
        if orbiter {
            role = try await satellites.create(pluginID: "codex", providerID: nil, configuration: .init(title: "Test role", goal: "Retry this question", directory: f.root.path))
            try await satellites.send(#require(role))
        } else {
            role = nil
            main.draft = "Retry this question"
            await main.send()
        }
        let ids = try orbiter ? satellites.record(forChatID: #require(role))?.messageIDs : main.record?.messageIDs
        let originalID = try #require(ids?.last)
        let original = try #require(try await f.interaction.store.message(originalID))
        try await f.complete(original, answer: authError, failure: true)
        let failed = try #require(try await f.interaction.store.message(original.id))
        let calls = LockIsolated(0)
        let recovery = AgentMessageAutoResume(file: f.root.appendingPathComponent("automatic-resume.json"), store: await f.interaction.store, eligible: { _ in true }, restart: { message, retryID, resumed in
            calls.withValue { $0 += 1 }
            #expect(try await f.interaction.store.message(message.id)?.recovery?.phase == .restarting)
            try await Task { @MainActor in
                let gate = f.gate
                let claim = gate.claim(paneID: message.instance.paneID)
                let index = try #require(f.observations.firstIndex { $0.matchesProcess(message.instance) })
                f.observations[index].processID += 1_000
                f.observations[index].processRuntimeID = "501:\(f.observations[index].processID):100:0"
                let live: AgentWorkflowInstance
                if mode == "startup-race" || mode == "manual-restart" {
                    f.observations[index].conversationID = mode == "startup-race" ? "" : message.instance.conversationID
                    f.observations[index].readiness = mode == "startup-race" ? .unavailable : .busy
                    if role != nil {
                        await satellites.refresh()
                    } else {
                        await main.refresh()
                    }
                    let paths = f.paths, hostID = f.hostID
                    let binding = if role != nil {
                        try await OrbiterStore(paths: paths, hostID: hostID).load().agents.first { $0.agentID == message.agentID }?.binding
                    } else {
                        try await OrbieStore(paths: paths, hostID: hostID).load().binding
                    }
                    #expect(binding?.conversationID == (mode == "startup-race" ? "" : message.instance.conversationID) && binding?.matchesProcess(message.instance) == false)
                    var scans = 0
                    f.beforeScan = {
                        scans += 1
                        if scans == 2 {
                            if mode == "manual-restart" {
                                try await gate.restart(paneID: message.instance.paneID, inputClaim: nil) { _ in }
                                f.observations[index].processID += 1_000
                                f.observations[index].processRuntimeID = "manually-resumed"
                            }
                            f.observations[index].conversationID = message.instance.conversationID
                            f.observations[index].readiness = .ready
                        }
                    }
                    defer { f.beforeScan = nil }
                    let catalog = try #require(f.catalog)
                    live = try await AgentMessageAutoResume.waitForReady(message.instance, timeout: .seconds(2), validate: {
                        try gate.validate(claim)
                        let orbie = try await OrbieStore(paths: paths, hostID: hostID).load()
                        let orbiters = try await OrbiterStore(paths: paths, hostID: hostID).load()
                        guard AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: orbie, orbiters: orbiters, afterResume: true) else {
                            throw AgentRestartError("The Orbie or Orbiter message changed. Nothing was retried.")
                        }
                    }, snapshot: { try await catalog.snapshot(refresh: true) }, inspect: { $0 })
                    #expect(scans >= 2)
                } else {
                    live = try #require(try await f.catalog.snapshot(refresh: true).first { $0.agentID == message.agentID })
                }
                try await resumed()
                #expect(try await f.interaction.store.message(message.id)?.recovery?.phase == .resending)
                if mode == "human-input" {
                    _ = try await f.gate.human(paneID: live.paneID) { }
                }
                if mode == "lost-reply" {
                    f.lostWriteReply = true
                }
                if mode == "newer-message" {
                    let newerID = UUID()
                    if let role {
                        try await satellites.send(role, text: "A newer question", messageID: newerID)
                    } else {
                        try await main.send(text: "A newer question", id: newerID)
                    }
                    try await f.complete(#require(try await f.interaction.store.message(newerID)))
                }
                if let role {
                    try await satellites.send(role, text: message.text, messageID: retryID, expected: live, automaticRetryOf: message.id, inputClaim: claim)
                } else {
                    try await main.send(text: message.text, id: retryID, expected: live, automaticRetryOf: message.id, inputClaim: claim)
                }
            }.value
        }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await recovery.completed(failed)
        await recovery.completed(failed)
        let saved = try #require(try await f.interaction.store.message(original.id))
        #expect(calls.value == 1)
        #expect(saved.issue == authError && saved.nativeEvent == failed.nativeEvent)
        let succeeds = mode == "success" || mode == "startup-race"
        #expect(saved.recovery?.phase == (succeeds ? .completed : .failed))
        let retryID = try #require(saved.recovery?.retryMessageID)
        let retry = try await f.interaction.store.message(retryID)
        if mode == "manual-restart" {
            #expect(retry == nil)
            #expect(saved.recovery?.detail?.contains("Terminal input changed") == true)
        }
        if succeeds || mode == "lost-reply" {
            #expect(f.writes.count == 2)
            #expect(retry?.text == original.text && retry?.retryOf == original.id)
            #expect(retry?.instance.matchesConversation(original.instance) == true)
            #expect(retry?.instance.matchesBinding(original.instance) == false)
            #expect(try AgentMessagePresentation.make(#require(retry), agentTitles: [:], offersGiveToOrbie: false).text.isEmpty)
            if succeeds {
                try await f.complete(#require(retry), answer: authError, failure: true)
                try await recovery.completed(#require(try await f.interaction.store.message(retryID)))
                #expect(calls.value == 1 && f.writes.count == 2)
            }
        } else if mode == "newer-message" {
            #expect(f.writes.count == 2 && retry == nil)
        } else {
            #expect(f.writes.count == 1)
        }
        try await f.cleanup()
    }

    @Test(arguments: ["old-process", "ready", "draft", "different-conversation", "inspection-race", "scan-race", "capability-race"])
    func waitsForNewVerifiedIdleProcess(mode: String) async throws {
        let f = try await AgentInteractionTestSupport()
        _ = try f.create(UUID(), pluginID: "codex", title: "Fixture", directory: f.root.path)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        f.observations[0].processID += 100
        f.observations[0].processRuntimeID = "new-runtime"
        var live = try #require(try await f.catalog.snapshot(refresh: true).first)
        if mode == "old-process" {
            live = original
        }
        if mode == "draft" {
            live.readiness = .draft
        }
        if mode == "different-conversation" {
            live.conversationID = "other"
        }
        let candidate = live
        let snapshots = LockIsolated(0), inspections = LockIsolated(0)
        do {
            let ready = try await AgentMessageAutoResume.waitForReady(original, timeout: .milliseconds(300), validate: { }, snapshot: {
                snapshots.withValue { $0 += 1 }
                if mode == "scan-race", snapshots.value == 1 {
                    throw AgentWorkflowInspectionUnavailable()
                }
                return [candidate]
            }, inspect: { value in
                inspections.withValue { $0 += 1 }
                if mode == "inspection-race", inspections.value == 1 {
                    throw AgentWorkflowInspectionUnavailable()
                }
                if mode == "capability-race", inspections.value == 1 {
                    var starting = value
                    starting.readiness = .unavailable
                    starting.capabilityIssue = "The new process has not registered its bridge yet."
                    return starting
                }
                return value
            })
            #expect(["ready", "inspection-race", "scan-race", "capability-race"].contains(mode))
            #expect(ready.matchesBinding(candidate) && !ready.matchesBinding(original))
        } catch {
            #expect(!["ready", "inspection-race", "scan-race", "capability-race"].contains(mode))
        }
        #expect(mode != "old-process" || inspections.value == 0)
        #expect(mode != "inspection-race" || snapshots.value >= 2)
        try await f.cleanup()
    }

    @Test
    func hostRestartEndsNoticeWithoutReplaying() async throws {
        let f = try await AgentInteractionTestSupport()
        _ = try f.create(UUID(), pluginID: "codex", title: "Fixture", directory: f.root.path)
        let current = try #require(try await f.catalog.snapshot(refresh: true).first)
        var original = AgentMessage(instance: current, text: "Unsent retry")
        original.status = .failed
        original.recovery = .init(retryMessageID: UUID(), phase: .resending)
        try await f.interaction.store.insert(original)
        try await f.restartInteraction()
        #expect(try await f.interaction.store.message(original.id)?.recovery?.phase == .interrupted)
        #expect(f.writes.isEmpty)
        try await f.cleanup()
    }
}

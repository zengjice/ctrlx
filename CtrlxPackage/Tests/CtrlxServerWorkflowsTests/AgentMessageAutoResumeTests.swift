import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentMessageAutoResumeTests {
    private let codexError = "Your access token could not be refreshed because you have since\nlogged out or signed in to another account. Please sign in again."

    @Test(arguments: ["codex", "traex", "claude-code", "antigravity"])
    func researchedAuthenticationMessages(pluginID: String) {
        let text = switch pluginID {
        case "codex",
             "traex": codexError
        case "claude-code": "OAuth token revoked · Please run /login"
        default: "UNAUTHENTICATED (code 401): Authentication expired. Please log back in."
        }
        #expect(AgentAuthenticationFailure.matches(pluginID: pluginID, text: text))
        #expect(AgentAuthenticationFailure.matches(pluginID: pluginID, text: "Error: " + text.uppercased()))
        #expect(!AgentAuthenticationFailure.matches(pluginID: pluginID, text: "The documentation explains: " + text))
        #expect(!AgentAuthenticationFailure.matches(pluginID: pluginID, text: "```\n" + text + "\n```"))
        #expect(!AgentAuthenticationFailure.matches(pluginID: pluginID, text: "Invalid API key · Fix external API key"))
        #expect(!AgentAuthenticationFailure.matches(pluginID: pluginID, text: "There was a network issue connecting to the server, please try again"))
        #expect(!AgentAuthenticationFailure.matches(pluginID: pluginID, text: "Quota exceeded"))
    }

    @Test(arguments: [
        "Login expired · Please run /login", "Login reached its time limit · Please run /login",
        "Not logged in · Please run /login", "Session expired. Please run /login to sign in again.",
        "Authentication required · Sign in again to continue",
        "API Error: 401 OAuth token has expired. Please obtain a new token or refresh your existing token.",
        "Failed to authenticate. API Error: 401 OAuth token has expired. Please obtain a new token or refresh your existing token.",
        #"API Error: 401 {"type":"error","error":{"type":"authentication_error","message":"OAuth token has expired. Please obtain a new token or refresh your existing token."}} · Please run /login"#,
    ])
    func claudeLoginMessages(text: String) {
        #expect(AgentAuthenticationFailure.matches(pluginID: "claude-code", text: text))
    }

    @Test(arguments: [
        "API Error: 401 } malformed {", "API Error: 401 not JSON",
        #"API Error: 401 {"error":{"type":"authentication_error","message":"Invalid API key"}}"#,
        #"API Error: 403 {"error":{"type":"authentication_error","message":"OAuth token has expired. Please obtain a new token or refresh your existing token."}}"#,
    ])
    func unrelatedOrMalformedErrorsAreNotRecoveryRules(text: String) {
        #expect(!AgentAuthenticationFailure.matches(pluginID: "claude-code", text: text))
        #expect(!AgentAuthenticationFailure.matches(pluginID: "unknown", text: codexError))
    }

    @Test("The actual Claude StopFailure envelope reaches the authentication matcher")
    func nativeClaudeAuthenticationFailure() throws {
        let text = "Please run /login · API Error: 401 OAuth token has expired. Please obtain a new token or refresh your existing token."
        let payload = try JSONSerialization.data(withJSONObject: [
            "prompt_id": "native", "transcript_path": "/private/native.jsonl", "hook_event_name": "StopFailure",
            "error": "authentication_failed", "last_assistant_message": text,
        ])
        let event = try #require(PluginWorkflowHook.event(payload: payload, nativeTurnKey: "prompt_id"))
        #expect(event.kind == .failed)
        #expect(AgentAuthenticationFailure.matches(pluginID: "claude-code", text: event.text))
    }

    private func message(_ f: AgentInteractionTestSupport, id: UUID = UUID(), succeeded: Bool = false, text: String? = nil) async throws -> AgentMessage {
        if f.observations.isEmpty {
            _ = try f.create(UUID(), pluginID: "codex", title: "Fixture", directory: f.root.path)
        }
        let instance = try #require(await f.catalog.snapshot(refresh: true).first)
        var message = AgentMessage(id: id, instance: instance, text: "Original request")
        message.status = succeeded ? .succeeded : .failed
        message.completedAt = Date()
        message.nativeEvent = .init(kind: succeeded ? .stopCandidate : .failed, nativeTurnID: id.uuidString, transcriptPath: f.root.appendingPathComponent("turn.jsonl").path, text: text ?? codexError)
        if succeeded {
            message.answer = text ?? "Verified normal answer"
        } else {
            message.issue = text ?? codexError
        }
        try await f.interaction.store.insert(message)
        return message
    }

    @Test("Only the enabled role's latest message and exact live binding authorize automatic recovery", arguments: [false, true])
    func roleScope(orbiter: Bool) async throws {
        let f = try await AgentInteractionTestSupport()
        let message = try await message(f)
        var main = OrbieRecord(hostID: f.hostID)
        main.enabled = true
        var record = OrbiterRecord(agentID: message.agentID, binding: message.instance)
        var orbiters = OrbiterIndex(hostID: f.hostID)
        if orbiter {
            record.messageIDs = [message.id]
            orbiters.agents = [record]
        } else {
            main.binding = message.instance
            main.messageIDs = [message.id]
        }
        #expect(AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: main, orbiters: orbiters))
        f.observations[0].processRuntimeID = "resumed-runtime"
        f.observations[0].processID += 1_000
        var resumed = try #require(try await f.catalog.snapshot(refresh: true).first)
        if orbiter {
            orbiters.agents[0].binding = resumed
        } else {
            main.binding = resumed
        }
        #expect(!AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: main, orbiters: orbiters))
        #expect(AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: main, orbiters: orbiters, afterResume: true))
        resumed.conversationID = ""
        if orbiter {
            orbiters.agents[0].binding = resumed
        } else {
            main.binding = resumed
        }
        #expect(!AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: main, orbiters: orbiters))
        #expect(AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: main, orbiters: orbiters, afterResume: true))
        resumed.workspacePane = .init(serverID: "replacement-server", sessionID: resumed.workspacePane.sessionID, windowID: resumed.workspacePane.windowID, paneID: resumed.workspacePane.paneID)
        if orbiter {
            orbiters.agents[0].binding = resumed
        } else {
            main.binding = resumed
        }
        #expect(!AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: main, orbiters: orbiters, afterResume: true))
        resumed.workspacePane = message.instance.workspacePane
        resumed.workingDirectory = "/another-workspace"
        if orbiter {
            orbiters.agents[0].binding = resumed
        } else {
            main.binding = resumed
        }
        #expect(!AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: main, orbiters: orbiters, afterResume: true))
        if orbiter {
            orbiters.agents[0].binding = message.instance
        } else {
            main.binding = message.instance
        }
        main.enabled = false
        #expect(!AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: main, orbiters: orbiters))
        #expect(!AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: main, orbiters: orbiters, afterResume: true))
        main.enabled = true
        if orbiter {
            orbiters.agents[0].messageIDs.append(UUID())
        } else {
            main.messageIDs.append(UUID())
        }
        #expect(!AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: main, orbiters: orbiters))
        #expect(!AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: main, orbiters: orbiters, afterResume: true))
        if orbiter {
            orbiters.agents[0].messageIDs = [message.id]
            _ = try f.create(UUID(), pluginID: "codex", title: "Replacement", directory: f.root.path)
            orbiters.agents[0].binding = try #require(await f.catalog.snapshot(refresh: true).last)
        } else {
            main.messageIDs = [message.id]
            main.binding?.conversationID = "replacement"
        }
        #expect(!AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: main, orbiters: orbiters))
        #expect(!AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: main, orbiters: orbiters, afterResume: true))
        try await f.cleanup()
    }

    @Test("An attempt survives Host restart; repeated errors do not loop, and a verified normal reply re-arms recovery")
    func persistentAttemptBudget() async throws {
        let f = try await AgentInteractionTestSupport()
        let restarts = LockIsolated(0)
        let file = f.root.appendingPathComponent("automatic-resume.json")
        let restart: @Sendable (AgentMessage, UUID, @escaping @Sendable () async throws -> Void) async throws -> Void = { _, _, _ in restarts.withValue { $0 += 1 } }
        let first = try await message(f)
        var recovery = AgentMessageAutoResume(file: file, store: await f.interaction.store, eligible: { _ in true }, restart: restart, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await recovery.completed(first)
        await recovery.completed(first)
        #expect(restarts.value == 1)
        #expect(try await f.interaction.store.message(first.id)?.recovery?.phase == .failed)
        recovery = AgentMessageAutoResume(file: file, store: await f.interaction.store, eligible: { _ in true }, restart: restart, onFailure: { Issue.record(Comment(rawValue: $0)) })
        try await recovery.completed(await message(f))
        #expect(restarts.value == 1)
        try await recovery.completed(await message(f, succeeded: true))
        try await recovery.completed(await message(f))
        #expect(restarts.value == 2)
        #expect(f.writes.isEmpty)
        try await f.cleanup()
    }

    @Test("A normal reply during an in-flight recovery still re-arms the next attempt")
    func normalReplyDuringRecovery() async throws {
        let f = try await AgentInteractionTestSupport()
        let restarts = LockIsolated(0), holding = LockIsolated(true)
        let recovery = AgentMessageAutoResume(file: f.root.appendingPathComponent("automatic-resume.json"), store: await f.interaction.store, eligible: { _ in true }, restart: { _, _, _ in
            restarts.withValue { $0 += 1 }
            while holding.value {
                try await Task.sleep(for: .milliseconds(5))
            }
        }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        let failure = try await message(f)
        let pending = Task { await recovery.completed(failure) }
        for _ in 0..<100 where restarts.value == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await recovery.completed(failure)
        try await recovery.completed(await message(f, succeeded: true))
        holding.setValue(false)
        await pending.value
        try await recovery.completed(await message(f))
        #expect(restarts.value == 2)
        try await f.cleanup()
    }

    @Test("A known preflight rejection permits a later message but never replays the failed message after Host restart")
    func preflightDoesNotSpendConversationBudget() async throws {
        let f = try await AgentInteractionTestSupport()
        let calls = LockIsolated(0)
        let file = f.root.appendingPathComponent("automatic-resume.json")
        let restart: @Sendable (AgentMessage, UUID, @escaping @Sendable () async throws -> Void) async throws -> Void = { _, _, _ in
            calls.withValue { $0 += 1 }
            throw AgentMessageAutoResume.PreflightFailure(reason: "The Agent has unsent terminal input. Its draft was kept.")
        }
        let original = try await message(f)
        var recovery = AgentMessageAutoResume(file: file, store: await f.interaction.store, eligible: { _ in true }, restart: restart, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await recovery.completed(original)
        await recovery.completed(original)
        #expect(calls.value == 1)
        #expect(try await f.interaction.store.message(original.id)?.recovery?.phase == .failed)
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        #expect(saved.first?["notStarted"] as? Bool == true)
        recovery = AgentMessageAutoResume(file: file, store: await f.interaction.store, eligible: { _ in true }, restart: restart, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await recovery.completed(original)
        #expect(calls.value == 1)
        let next = try await message(f)
        await recovery.completed(next)
        await recovery.completed(next)
        #expect(calls.value == 2)
        #expect(f.writes.isEmpty)
        try await f.cleanup()
    }

    @Test("Legacy recovery intents remain spent without proof that exit never started")
    func legacyAttemptIsNotRearmed() async throws {
        let f = try await AgentInteractionTestSupport()
        let original = try await message(f)
        let file = f.root.appendingPathComponent("automatic-resume.json")
        try JSONSerialization.data(withJSONObject: [[
            "agentID": ["hostID": original.agentID.hostID.uuidString, "paneID": original.agentID.paneID.uuidString],
            "pluginID": original.instance.pluginID, "conversationID": original.instance.conversationID,
            "messageID": original.id.uuidString,
        ]]).write(to: file)
        let calls = LockIsolated(0)
        let recovery = AgentMessageAutoResume(file: file, store: await f.interaction.store, eligible: { _ in true }, restart: { _, _, _ in calls.withValue { $0 += 1 } }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        let next = try await message(f)
        await recovery.completed(next)
        #expect(calls.value == 0)
        #expect(try await f.interaction.store.message(next.id)?.recovery?.detail?.contains("previous recovery") == true)
        try await f.cleanup()
    }

    private func legacyFixture(_ f: AgentInteractionTestSupport, finalReply: Bool = false) async throws -> (AgentMessage, URL) {
        let original = try await message(f, succeeded: finalReply, text: codexError)
        let event = try #require(original.nativeEvent)
        try await f.interaction.store.update(original.id) {
            $0.nativeEvent = finalReply ? event : .init(kind: .submitted, nativeTurnID: original.id.uuidString, transcriptPath: event.transcriptPath, text: original.text)
            $0.recovery = .init(retryMessageID: UUID(), phase: .failed, detail: "The Agent is not idle or has unsent input. Its current work and draft were kept.")
        }
        let saved = try #require(try await f.interaction.store.message(original.id))
        let file = f.root.appendingPathComponent("automatic-resume.json")
        try JSONSerialization.data(withJSONObject: [[
            "agentID": ["hostID": saved.agentID.hostID.uuidString, "paneID": saved.agentID.paneID.uuidString],
            "pluginID": saved.instance.pluginID, "conversationID": saved.instance.conversationID,
            "messageID": saved.id.uuidString,
        ]]).write(to: file)
        return (saved, file)
    }

    @Test("A legacy preflight rejection releases only a later message after live process verification", arguments: [false, true], [false, true])
    func verifiedLegacyPreflightAllowsLaterMessage(verified: Bool, finalReply: Bool) async throws {
        let f = try await AgentInteractionTestSupport()
        let (original, file) = try await legacyFixture(f, finalReply: finalReply)
        let next = try await message(f)
        let checks = LockIsolated(0), restarts = LockIsolated(0)
        let recovery = AgentMessageAutoResume(file: file, store: await f.interaction.store, eligible: { $0.id == next.id }, verifyLegacyProcess: { instance in
            #expect(instance.matchesBinding(original.instance))
            checks.withValue { $0 += 1 }
            return verified
        }, restart: { _, _, _ in
            restarts.withValue { $0 += 1 }
            throw AgentMessageAutoResume.PreflightFailure(reason: "Fixture retained the terminal draft")
        }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await recovery.completed(next)
        await recovery.completed(next)
        await recovery.completed(original)
        #expect(checks.value == 1)
        #expect(restarts.value == (verified ? 1 : 0))
        #expect(try await f.interaction.store.message(original.id) == original)
        let notice = try #require(try await f.interaction.store.message(next.id)?.recovery)
        #expect(notice.phase == .failed)
        #expect(notice.detail?.contains(verified ? "Fixture retained" : "previous recovery") == true)
        let attempts = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        #expect(attempts.first?["messageID"] as? String == (verified ? next.id : original.id).uuidString)
        #expect((attempts.first?["notStarted"] as? Bool) == (verified ? true : nil))
        #expect(f.writes.isEmpty)
        try await f.cleanup()
    }

    @Test("Incomplete, started or changed legacy evidence cannot release recovery", arguments: [
        "unknown-result", "interrupted", "retry-exists", "process", "conversation", "directory", "unconfirmed", "retry-message", "started",
    ])
    func unsafeLegacyEvidenceRemainsSpent(reason: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let (original, file) = try await legacyFixture(f)
        var next = try await message(f)
        switch reason {
        case "unknown-result": try await f.interaction.store.update(original.id) { $0.recovery?.detail = "An unknown restart failure" }
        case "interrupted": try await f.interaction.store.update(original.id) { $0.recovery?.phase = .interrupted }
        case "retry-exists":
            let retryID = try #require(original.recovery?.retryMessageID)
            _ = try await message(f, id: retryID)
        case "process":
            f.observations[0].processRuntimeID = "replacement-process"
            next.instance = try #require(await f.catalog.snapshot(refresh: true).first)
        case "conversation": try await f.interaction.store.update(original.id) { $0.instance.conversationID = "replacement-conversation" }
        case "directory": next.instance.workingDirectory += "/moved"
        case "unconfirmed": try await f.interaction.store.update(original.id) { $0.nativeEvent = nil }
        case "retry-message": next.retryOf = original.id
        case "started":
            var attempts = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
            attempts[0]["notStarted"] = false
            try JSONSerialization.data(withJSONObject: attempts).write(to: file)
        default: Issue.record("Unknown fixture")
        }
        let candidate = next
        try await f.interaction.store.update(next.id) { $0 = candidate }
        let checks = LockIsolated(0), restarts = LockIsolated(0)
        let recovery = AgentMessageAutoResume(file: file, store: await f.interaction.store, eligible: { _ in true }, verifyLegacyProcess: { _ in
            checks.withValue { $0 += 1 }
            return true
        }, restart: { _, _, _ in restarts.withValue { $0 += 1 } }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await recovery.completed(candidate)
        #expect(checks.value == 0 && restarts.value == 0)
        #expect(try await f.interaction.store.message(candidate.id)?.recovery?.detail?.contains("previous recovery") == true)
        #expect(f.writes.isEmpty)
        try await f.cleanup()
    }

    @Test("Legacy verification rechecks saved evidence, ownership and attempt state after suspension", arguments: ["message", "role", "attempt", "inspection-error"])
    func legacyVerificationRejectsChangesDuringInspection(change: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let (original, file) = try await legacyFixture(f)
        let next = try await message(f)
        let eligible = LockIsolated(true), restarts = LockIsolated(0)
        let recovery = AgentMessageAutoResume(file: file, store: await f.interaction.store, eligible: { _ in eligible.value }, verifyLegacyProcess: { _ in
            switch change {
            case "message": try await f.interaction.store.update(original.id) { $0.recovery?.phase = .interrupted }
            case "role": eligible.setValue(false)
            case "attempt": try Data("[]".utf8).write(to: file)
            case "inspection-error": throw AgentWorkflowInspectionUnavailable()
            default: Issue.record("Unknown fixture")
            }
            return true
        }, restart: { _, _, _ in restarts.withValue { $0 += 1 } }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await recovery.completed(next)
        #expect(restarts.value == 0 && f.writes.isEmpty)
        if change != "role" {
            #expect(try await f.interaction.store.message(next.id)?.recovery?.phase == .failed)
        }
        if change == "attempt" {
            #expect(try Data(contentsOf: file) == Data("[]".utf8))
        }
        try await f.cleanup()
    }

    @Test("A late old reply cannot re-arm recovery after a newer authentication failure")
    func staleSuccessCannotClearBudget() async throws {
        let f = try await AgentInteractionTestSupport()
        let restarts = LockIsolated(0), latest = LockIsolated(UUID())
        let recovery = AgentMessageAutoResume(file: f.root.appendingPathComponent("automatic-resume.json"), store: await f.interaction.store, eligible: { $0.id == latest.value }, restart: { _, _, _ in restarts.withValue { $0 += 1 } }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        let success = try await message(f, succeeded: true)
        let failure = try await message(f)
        latest.setValue(failure.id)
        await recovery.completed(failure)
        await recovery.completed(success)
        let repeated = try await message(f)
        latest.setValue(repeated.id)
        await recovery.completed(repeated)
        #expect(restarts.value == 1)
        try await f.cleanup()
    }

    @Test("A restart is not dispatched if its durable intent cannot be saved")
    func storageFailureKeepsAgentRunning() async throws {
        let f = try await AgentInteractionTestSupport()
        let restarts = LockIsolated(0), errors = LockIsolated(0)
        let file = f.root.appendingPathComponent("invalid-intent.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let recovery = AgentMessageAutoResume(file: file, store: await f.interaction.store, eligible: { _ in true }, restart: { _, _, _ in restarts.withValue { $0 += 1 } }, onFailure: { _ in errors.withValue { $0 += 1 } })
        try await recovery.completed(await message(f))
        #expect(restarts.value == 0)
        #expect(errors.value == 1)
        try await f.cleanup()
    }

    @Test("Unassociated, unconfirmed, and failed-restart messages never cause repeated launches")
    func rejectedAndFailedRecovery() async throws {
        let f = try await AgentInteractionTestSupport()
        let restarts = LockIsolated(0), eligible = LockIsolated(false)
        let recovery = AgentMessageAutoResume(file: f.root.appendingPathComponent("automatic-resume.json"), store: await f.interaction.store, eligible: { _ in eligible.value }, restart: { _, _, _ in
            restarts.withValue { $0 += 1 }
            throw AgentRestartError("Sign in is still required")
        }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        let original = try await message(f)
        await recovery.completed(original)
        #expect(restarts.value == 0)
        eligible.setValue(true)
        var unconfirmed = original
        unconfirmed.nativeEvent = nil
        await recovery.completed(unconfirmed)
        #expect(restarts.value == 0)
        await recovery.completed(original)
        await recovery.completed(original)
        #expect(restarts.value == 1)
        #expect(try await f.interaction.store.message(original.id)?.recovery?.detail?.contains("Sign in is still required") == true)
        try await f.cleanup()
    }

    @Test("A verified native failure or reply reaches automatic recovery without an open panel", arguments: ["codex", "claude-code", "antigravity", "traex"], [false, true])
    func messageCompletionCallback(pluginID: String, failure: Bool) async throws {
        let f = try await AgentInteractionTestSupport()
        let main = await f.orbie()
        try await main.create(pluginID: pluginID, providerID: nil)
        let errorText = switch pluginID {
        case "claude-code": "Please run /login · API Error: 401 OAuth token has expired. Please obtain a new token or refresh your existing token."
        case "antigravity": "Authentication expired. Please log back in."
        default: codexError
        }
        let restarts = LockIsolated(0)
        let recovery = AgentMessageAutoResume(file: f.root.appendingPathComponent("automatic-resume.json"), store: await f.interaction.store, eligible: { message in
            let record = try await OrbieStore(paths: f.paths, hostID: f.hostID).load()
            return AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: record, orbiters: .init(hostID: f.hostID))
        }, restart: { _, _, _ in restarts.withValue { $0 += 1 } }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        f.onCompleted = { await recovery.completed($0) }
        main.draft = "One request only"
        await main.send()
        let record = try #require(main.record)
        let saved = try #require(try await f.interaction.store.messages(record.messageIDs).last)
        try await f.complete(saved, answer: errorText, failure: failure)
        for _ in 0..<100 {
            if try await f.interaction.store.message(saved.id)?.recovery?.phase == .failed {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(restarts.value == 1)
        #expect(f.writes.count == 1)
        #expect(try await f.interaction.store.message(saved.id)?.answer == (failure ? nil : errorText))
        await f.interaction.shutdown()
        #expect(try await f.interaction.availability(saved.agentID) != nil)
        try await f.cleanup()
    }

    @Test("String-encoded Codex login errors reach authentication matching while stream disconnects stay excluded", arguments: ["codex", "traex"])
    func stringEncodedErrorsRespectAuthenticationBoundary(pluginID: String) throws {
        let loginError = pluginID == "traex"
            ? "Your access token could not be refreshed. Please log out and sign in again."
            : codexError
        for (text, expectsAuth) in [
            (loginError, true),
            (AgentWorkflowRetryPolicyTests.streamResponseFailed, false),
            (AgentWorkflowRetryPolicyTests.streamClosedBeforeCompleted, false),
        ] {
            var parser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "turn")
            _ = try parser.consume(JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": ["id": "session"]]))
            let outcome = try parser.consume(JSONSerialization.data(withJSONObject: [
                "type": "event_msg",
                "payload": ["type": "task_complete", "turn_id": "turn", "last_agent_message": NSNull(), "error": text],
            ]))
            guard case let .failed(reason)? = outcome else {
                Issue.record("Expected failed outcome")
                return
            }
            #expect(reason == text)
            #expect(AgentAuthenticationFailure.matches(pluginID: pluginID, text: reason) == expectsAuth)
        }
    }
}

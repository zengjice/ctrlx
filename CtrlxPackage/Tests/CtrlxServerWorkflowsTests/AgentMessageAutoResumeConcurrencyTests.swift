import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import ConcurrencyExtras
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentMessageAutoResumeConcurrencyTests {
    private actor CompletionGate {
        let count: Int
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []

        init(count: Int) {
            self.count = count
        }

        func wait() async {
            guard !opened else { return }
            if waiters.count == count - 1 {
                opened = true
                for waiter in waiters {
                    waiter.resume()
                }
                waiters.removeAll()
            } else {
                await withCheckedContinuation { waiters.append($0) }
            }
        }
    }

    private func completion(_ instance: AgentWorkflowInstance, store: AgentMessageStore, succeeded: Bool = false) async throws -> AgentMessage {
        let text = succeeded ? "Verified normal reply" : "Your access token could not be refreshed. Please log out and sign in again."
        var message = AgentMessage(instance: instance, text: "Fixture request")
        message.status = succeeded ? .succeeded : .failed
        message.completedAt = Date()
        message.nativeEvent = .init(kind: succeeded ? .stopCandidate : .failed, nativeTurnID: message.id.uuidString, transcriptPath: instance.workingDirectory + "/fixture.jsonl", text: text)
        if succeeded {
            message.answer = text
        } else {
            message.issue = text
        }
        try await store.insert(message)
        return message
    }

    @Test("Distinct Agents retain independent recovery budgets across concurrent completion and Host restart", arguments: [2, 16], [false, true])
    func independentBudgets(count: Int, concurrent: Bool) async throws {
        let f = try await AgentInteractionTestSupport()
        for index in 0..<count {
            _ = try f.create(UUID(), pluginID: "codex", title: "Fixture \(index)", directory: f.root.path)
        }
        let instances = try await f.catalog.snapshot(refresh: true)
        try #require(instances.count == count)
        let store = await f.interaction.store
        var messages: [AgentMessage] = []
        for instance in instances {
            try messages.append(await completion(instance, store: store))
        }
        let file = f.root.appendingPathComponent("automatic-resume.json")
        let gate = CompletionGate(count: concurrent ? count : 1)
        let calls = LockIsolated<[AgentID: Int]>([:])
        func recovery() -> AgentMessageAutoResume {
            AgentMessageAutoResume(file: file, store: store, eligible: { _ in
                await gate.wait()
                return true
            }, restart: { message, _, _ in
                calls.withValue { $0[message.agentID, default: 0] += 1 }
                throw AgentRestartError("Fixture restart began but failed")
            }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        }
        func savedIDs() throws -> Set<UUID> {
            let entries = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
            return Set(entries.compactMap { ($0["messageID"] as? String).flatMap(UUID.init(uuidString:)) })
        }
        let first = recovery()
        if concurrent {
            await withTaskGroup(of: Void.self) { group in
                for message in messages {
                    group.addTask { await first.completed(message) }
                }
            }
        } else {
            for message in messages {
                await first.completed(message)
            }
        }
        #expect(try savedIDs() == Set(messages.map(\.id)))
        #expect(calls.value.count == count && calls.value.values.allSatisfy { $0 == 1 })

        let restored = recovery()
        for message in messages {
            await restored.completed(message)
        }
        for instance in instances {
            try await restored.completed(completion(instance, store: store))
        }
        #expect(calls.value.values.allSatisfy { $0 == 1 })
        #expect(try savedIDs() == Set(messages.map(\.id)))

        let instance = try #require(instances.first)
        try await restored.completed(completion(instance, store: store, succeeded: true))
        #expect(try savedIDs() == Set(messages.dropFirst().map(\.id)))
        let next = try await completion(instance, store: store)
        await restored.completed(next)
        #expect(calls.value[instance.agentID] == 2)
        #expect(instances.dropFirst().allSatisfy { calls.value[$0.agentID] == 1 })
        #expect(try savedIDs() == Set(messages.dropFirst().map(\.id) + [next.id]))
        #expect(f.writes.isEmpty)
        try await f.cleanup()
    }
}

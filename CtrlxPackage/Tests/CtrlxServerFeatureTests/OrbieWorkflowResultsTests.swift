import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct OrbieWorkflowResultsTests {
    typealias Fixture = OrbieManagementTests.Fixture

    private func request(_ x: Fixture, summarize: Bool = true) async throws -> (UUID, UUID, [String: JSONValue]) {
        let parent = UUID()
        try await x.main.send(text: "Run the saved workflow and report", id: parent)
        let transcript = x.f.root.appendingPathComponent("orbie.jsonl")
        try (JSONEncoder().encode(["id": parent.uuidString]) + Data([10])).write(to: transcript)
        let path = transcript.path
        try await x.f.interaction.store.update(parent) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: parent.uuidString, transcriptPath: path, text: $0.prompt)
        }
        let node = AgentWorkflowNode(name: "Report", content: .init(text: "Verified deliverable"))
        let definition = AgentWorkflowDefinition(name: "Research", hostID: x.f.hostID, nodes: [node], edges: [], entryNodeID: node.id)
        let saved = try await x.workflow.save(definition, expectedRevision: nil)
        let runID = UUID()
        return (parent, runID, ["id": .string(saved.id.uuidString), "revision": .int(saved.revision), "requestID": .string(runID.uuidString), "expiresAt": .string(ISO8601DateFormatter().string(from: .now.addingTimeInterval(3_600))), "summarize": .bool(summarize)])
    }

    private func finish(_ x: Fixture, parent: UUID) async throws {
        try await x.f.interaction.store.update(parent) {
            $0.status = .succeeded
            $0.nativeEvent = .init(kind: .stopCandidate, nativeTurnID: parent.uuidString, transcriptPath: $0.nativeEvent?.transcriptPath ?? "original", text: "Workflow started")
            $0.answer = "Workflow started"
            $0.completedAt = Date()
        }
        await x.main.refresh()
    }

    private func settle(_ x: Fixture, runID: UUID, status: AgentWorkflowRunStatus) async throws -> AgentWorkflowArchive {
        var archive = try await x.workflow.snapshot()
        let i = try #require(archive.runs.firstIndex { $0.id == runID })
        archive.runs[i].status = status
        if status == .completed {
            let invocationID = UUID()
            let call = AgentWorkflowInvocation(id: invocationID, nodeID: archive.runs[i].definition.entryNodeID, round: archive.runs[i].round, delivery: .init(runID: runID, round: archive.runs[i].round, invocationID: invocationID, toAgentID: nil, sources: [], input: .init(text: "Task")), createdAt: .now)
            archive.runs[i].invocations = [call]
            archive.runs[i].invocations[0].status = .succeeded
            archive.runs[i].invocations[0].result = .init(invocationID: call.id, nativeTurnID: "verified-turn", text: "Verified deliverable", completedAt: .now)
        } else {
            archive.runs[i].issue = "Needs human review"
        }
        try await x.workflowStore.commit(archive)
        try await x.f.interaction.store.reconcileWorkflowResults(archive)
        return archive
    }

    @Test(arguments: [true, false])
    func workflowCompletionReturnsToOriginalRequestAcrossRestart(summarize: Bool) async throws {
        let x = try await Fixture()
        let (parent, runID, params) = try await request(x, summarize: summarize)
        #expect(await x.call("workflows.start", params).ok)
        #expect(await x.call("workflows.start", params).ok)
        #expect(try await x.workflow.snapshot().runs.count == 1)
        let initial = try #require(try await x.f.interaction.store.message(parent))
        let link = try #require(initial.delegations?.first)
        #expect(link.requestID == runID && link.workflowDefinitionID != nil && link.summarize == summarize)
        #expect(try await x.workflow.snapshot().retainedRunIDs?.contains(runID) == true)
        try await finish(x, parent: parent)
        #expect(await x.call("workflows.start", params).ok)
        #expect(try await x.workflow.snapshot().runs.count == 1)
        let archive = try await settle(x, runID: runID, status: .completed)
        let cold = AgentMessageStore(directory: x.f.root.appendingPathComponent("messages"))
        try await cold.reconcileWorkflowResults(archive, recovering: true)
        let projected = try #require(try await cold.messages([parent]).first)
        #expect(projected.delegationReports.first?.text.contains("Verified deliverable") == true)
        let actions = AgentMessagePresentation.make(projected, agentTitles: [:], offersGiveToOrbie: false).actions
        #expect(actions.contains { $0.id == "workflow-run:\(runID)" })
        try await x.main.reconcileDelegations { _, _ in }
        if summarize {
            #expect(x.f.writes.count == 2)
            #expect(x.f.writes.last?.contains("ctrlx orbie workflows run \(runID)") == true)
            #expect(x.f.writes.last?.contains("Verified deliverable") == false)
        } else {
            #expect(x.f.writes.count == 1)
        }
        try await x.main.reconcileDelegations { _, _ in }
        #expect(x.f.writes.count == (summarize ? 2 : 1))
        try await x.f.cleanup()
    }

    @Test(arguments: [AgentWorkflowRunStatus.paused, .ended])
    func attentionAndTerminationDoNotPretendSuccess(status: AgentWorkflowRunStatus) async throws {
        let x = try await Fixture()
        let (parent, runID, params) = try await request(x)
        #expect(await x.call("workflows.start", params).ok)
        _ = try await settle(x, runID: runID, status: status)
        let projected = try #require(try await x.f.interaction.store.messages([parent]).first)
        let report = try #require(projected.delegationReports.first)
        #expect(report.attention && report.finished == (status == .ended))
        #expect(report.text.contains("Needs human review") && !report.text.contains("Completed"))
        #expect(x.f.writes.count == 1)
        try await x.f.cleanup()
    }

    @Test
    func newerRequestPreventsOldWorkflowFromStartingReview() async throws {
        let x = try await Fixture()
        let (parent, runID, params) = try await request(x)
        #expect(await x.call("workflows.start", params).ok)
        try await finish(x, parent: parent)
        try await x.main.send(text: "New unrelated request", id: UUID())
        _ = try await settle(x, runID: runID, status: .completed)
        try await x.main.reconcileDelegations { _, _ in }
        #expect(x.f.writes.count == 2)
        try await x.f.cleanup()
    }

    @Test
    func interruptedStartIsReportedAfterRestartWithoutResending() async throws {
        let x = try await Fixture()
        let (parent, runID, params) = try await request(x)
        let caller = try #require(x.main.instance)
        let definitionID = try #require(UUID(uuidString: params["id"]?.stringValue ?? ""))
        _ = try await x.f.interaction.store.reserveWorkflow(parentID: parent, caller: caller, request: .init(requestID: runID, messageID: UUID(), fingerprint: Data(), notify: false, summarize: true, workflowDefinitionID: definitionID))
        let archive = try await x.workflow.snapshot()
        try await x.f.interaction.store.reconcileWorkflowResults(archive)
        let inFlight = try #require(try await x.f.interaction.store.messages([parent]).first)
        #expect(inFlight.delegationReports.first?.finished == false)
        let cold = AgentMessageStore(directory: x.f.root.appendingPathComponent("messages"))
        try await cold.reconcileWorkflowResults(archive, recovering: true)
        let saved = try #require(try await cold.messages([parent]).first)
        #expect(saved.delegationReports.first?.finished == true && saved.delegationReports.first?.attention == true)
        #expect(saved.delegationReports.first?.text.contains("interrupted") == true && x.f.writes.count == 1)
        try await x.f.cleanup()
    }

    @Test
    func staleWorkflowSnapshotsCannotReplaceACompletedReport() async throws {
        let x = try await Fixture()
        let (parent, runID, params) = try await request(x)
        #expect(await x.call("workflows.start", params).ok)
        var old = try await x.workflow.snapshot()
        old.runs[0].revision = 1
        var newer = old
        newer.runs[0].revision = 5
        newer.runs[0].status = .ended
        newer.runs[0].issue = "Stopped by user"
        try await x.f.interaction.store.reconcileWorkflowResults(newer)
        try await x.f.interaction.store.reconcileWorkflowResults(old)
        let message = try #require(try await x.f.interaction.store.messages([parent]).first)
        #expect(message.delegationReports.first?.text.contains("Stopped by user") == true)
        #expect(message.delegationReports.first?.finished == true)
        #expect(message.delegations?.first?.requestID == runID)
        try await x.f.cleanup()
    }

    @Test(arguments: ["approved", "retried", "pending", "failed"])
    func reviewUsesCurrentExecutionsAndUnresolvedApprovals(mode: String) async throws {
        let x = try await Fixture()
        let (parent, runID, params) = try await request(x)
        #expect(await x.call("workflows.start", params).ok)
        try await finish(x, parent: parent)
        var archive = try await settle(x, runID: runID, status: .completed)
        let index = try #require(archive.runs.firstIndex { $0.id == runID })
        let output = try #require(archive.runs[index].invocations.first)
        if mode == "approved" || mode == "pending" {
            let node = AgentWorkflowNode(name: "Approve", approval: "Review proposal")
            archive.runs[index].definition.nodes.append(node)
            let id = UUID()
            var call = AgentWorkflowInvocation(id: id, nodeID: node.id, round: 1, delivery: .init(runID: runID, round: 1, invocationID: id, toAgentID: nil, sources: [], input: .init(text: "Proposal")), createdAt: .now)
            var approval = try AgentWorkflowApproval(actionID: output.nodeID, target: #require(x.main.instance), expiresAt: .now.addingTimeInterval(3_600))
            if mode == "approved" {
                approval.approved = true
                approval.decidedAt = .now
                approval.decidedBy = "Host"
                call.status = .succeeded
                call.result = .init(invocationID: id, nativeTurnID: nil, text: "Proposal", completedAt: .now)
            } else {
                archive.runs[index].status = .paused
                call.status = .pending
            }
            call.approval = approval
            archive.runs[index].invocations.insert(call, at: 0)
        } else {
            let id = UUID()
            var failed = AgentWorkflowInvocation(id: id, nodeID: output.nodeID, round: output.round, delivery: .init(runID: runID, round: output.round, invocationID: id, toAgentID: nil, sources: [], input: .init(text: "Task")), createdAt: .now)
            failed.status = .failed
            failed.issue = "Earlier attempt failed"
            if mode == "retried" {
                archive.runs[index].invocations.insert(failed, at: 0)
            } else {
                archive.runs[index].invocations.append(failed)
                archive.runs[index].status = .paused
            }
        }
        archive.runs[index].revision += 1
        try await x.workflowStore.commit(archive)
        try await x.f.interaction.store.reconcileWorkflowResults(archive)
        let saved = try #require(try await x.f.interaction.store.messages([parent]).first)
        let reviewable = mode == "approved" || mode == "retried"
        #expect(saved.delegationReports.first?.attention == !reviewable)
        if reviewable {
            #expect(saved.delegationReports.first?.text.contains("Answer the question") == false)
        }
        try await x.main.reconcileDelegations { _, _ in }
        #expect(x.f.writes.count == (reviewable ? 2 : 1))
        try await x.main.reconcileDelegations { _, _ in }
        #expect(x.f.writes.count == (reviewable ? 2 : 1))
        try await x.f.cleanup()
    }

    @Test(arguments: [false, true])
    func independentWorkflowCanStartWithCompletedChatHistory(hasHistory: Bool) async throws {
        let x = try await Fixture()
        var history: UUID?
        if hasHistory {
            let id = UUID()
            try await x.main.send(text: "Earlier question", id: id)
            try await x.f.complete(#require(try await x.f.interaction.store.message(id)))
            await x.main.refresh()
            history = id
        }
        let node = AgentWorkflowNode(name: "Independent", content: .init(text: "Task"))
        let definition = try await x.workflow.save(.init(name: "Independent", hostID: x.f.hostID, nodes: [node], edges: [], entryNodeID: node.id), expectedRevision: nil)
        let params: [String: JSONValue] = ["id": .string(definition.id.uuidString), "revision": .int(definition.revision), "requestID": .string(UUID().uuidString), "expiresAt": .string(ISO8601DateFormatter().string(from: .now.addingTimeInterval(3_600)))]
        #expect(await x.call("workflows.start", params).ok)
        #expect(try await x.workflow.snapshot().runs.count == 1)
        if let history {
            #expect(try await x.f.interaction.store.message(history)?.delegations == nil)
            var explicit = params
            explicit["requestID"] = .string(UUID().uuidString)
            explicit["parentMessageID"] = .string(history.uuidString)
            #expect(await !x.call("workflows.start", explicit).ok)
            #expect(try await x.workflow.snapshot().runs.count == 1)
        }
        let active = UUID()
        try await x.main.send(text: "A later task", id: active)
        try await x.f.interaction.store.update(active) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: active.uuidString, transcriptPath: "later", text: $0.prompt)
        }
        let retry = await x.call("workflows.start", params)
        #expect(retry.ok, "\(retry.error?.message ?? "")")
        #expect(try await x.f.interaction.store.message(active)?.delegations == nil)
        #expect(try await x.workflow.snapshot().runs.count == 1)
        try await x.f.cleanup()
    }

    @Test(arguments: [false, true])
    func failedStartMustRevalidateItsParentBeforeCreatingARun(finishBeforeRetry: Bool) async throws {
        let x = try await Fixture()
        let (parent, runID, base) = try await request(x)
        _ = try x.f.create(UUID(), pluginID: "codex", title: "Worker", directory: x.f.root.path)
        let chosen = try await x.discover("Worker")
        let role = UUID(), node = AgentWorkflowNode(name: "Work", agentInstanceID: role)
        var definition = AgentWorkflowDefinition(name: "Busy worker", hostID: x.f.hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Task"), participants: [.init(agentInstanceID: role, name: "Worker")])
        definition.usesRoles = true
        let savedDefinition = try await x.workflow.save(definition, expectedRevision: nil)
        var params = base
        params["id"] = .string(savedDefinition.id.uuidString)
        params["roleBindings"] = .object([role.uuidString: .object(chosen)])
        let workerIndex = try #require(x.f.observations.indices.last)
        x.f.observations[workerIndex].readiness = .busy
        #expect(await !x.call("workflows.start", params).ok)
        #expect(try await x.workflow.snapshot().runs.isEmpty)
        let initial = try #require(try await x.f.interaction.store.messages([parent]).first)
        #expect(initial.delegationReports.first?.attention == true)
        #expect(!AgentMessagePresentation.make(initial, agentTitles: [:], offersGiveToOrbie: false).actions.contains { $0.id.hasPrefix("workflow-run:") })
        if finishBeforeRetry {
            try await finish(x, parent: parent)
            try await x.main.reconcileDelegations { _, _ in }
            #expect(try await x.f.interaction.store.message(parent)?.delegationNotified == true)
        }
        x.f.observations[workerIndex].readiness = .ready
        #expect(await x.call("workflows.start", params).ok == !finishBeforeRetry)
        let runs = try await x.workflow.snapshot().runs
        #expect(runs.count == (finishBeforeRetry ? 0 : 1))
        let current = try #require(try await x.f.interaction.store.messages([parent]).first)
        let actions = AgentMessagePresentation.make(current, agentTitles: [:], offersGiveToOrbie: false).actions
        #expect(actions.contains { $0.id == "workflow-run:\(runID)" } == !finishBeforeRetry)
        try await x.f.cleanup()
    }

    @Test(arguments: [false, true], [false, true])
    func endingParentDuringStartupRetryKeepsTracking(cancelled: Bool, succeeds: Bool) async throws {
        let x = try await Fixture()
        let (parent, runID, base) = try await request(x)
        let caller = try #require(x.main.instance)
        _ = try x.f.create(UUID(), pluginID: "codex", title: "Worker", directory: x.f.root.path)
        let chosen = try await x.discover("Worker")
        let role = UUID(), node = AgentWorkflowNode(name: "Work", agentInstanceID: role)
        var definition = AgentWorkflowDefinition(name: "Startup retry", hostID: x.f.hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Task"), participants: [.init(agentInstanceID: role, name: "Worker")])
        definition.usesRoles = true
        let savedDefinition = try await x.workflow.save(definition, expectedRevision: nil)
        var params = base
        params["id"] = .string(savedDefinition.id.uuidString)
        params["roleBindings"] = .object([role.uuidString: .object(chosen)])
        let workerIndex = try #require(x.f.observations.indices.last)
        x.f.observations[workerIndex].readiness = .busy
        #expect(await !x.call("workflows.start", params).ok)
        #expect(try await x.workflow.snapshot().runs.isEmpty)
        let failed = try #require(try await x.f.interaction.store.message(parent)?.delegations?.first)
        #expect(failed.workflowReport?.finished == true)

        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let service = AgentWorkflowService(store: x.workflowStore, scan: { _ in
            entered.continuation.yield(())
            for await _ in release.stream {
                break
            }
            return await x.f.observations
        }, schedule: { _ in })
        let manager = OrbieManagementService(orbiters: x.orbiters, interaction: x.f.interaction, workflows: { service })
        params["parentMessageID"] = .string(parent.uuidString)
        let retryParams = params
        let retry = Task {
            do { return try await manager.handle(.init(id: "retry", method: "orbie.workflows.start", params: retryParams), caller: caller) }
            catch { entered.continuation.finish()
                throw error
            }
        }
        defer {
            retry.cancel()
            entered.continuation.finish()
            release.continuation.finish()
        }
        var entry = entered.stream.makeAsyncIterator()
        try #require(await entry.next() != nil)
        let preparing = try #require(try await x.f.interaction.store.message(parent)?.delegations?.first)
        #expect(preparing.issue == nil && preparing.workflowReport == nil && !preparing.alerted)

        let store = await x.f.interaction.store
        let changes = await store.changes()
        let processed = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let endStatus: AgentWorkflowInvocationStatus = cancelled ? .cancelled : .succeeded
        let observer = Task {
            defer { processed.continuation.finish() }
            for await _ in changes {
                _ = try await store.consumeDelegations(parent)
                if let message = try await store.messages([parent]).first, message.status == endStatus {
                    processed.continuation.yield(message.delegationReports.first?.finished == true)
                }
            }
        }
        defer { observer.cancel()
            processed.continuation.finish()
        }
        if cancelled {
            try await x.f.interaction.stopWaiting(parent, expectedInstance: caller)
        } else {
            try await finish(x, parent: parent)
        }
        var observations = processed.stream.makeAsyncIterator()
        let prematurelyFinished = try #require(await observations.next() as Bool?)
        #expect(!prematurelyFinished)
        #expect(await store.trackedParents.contains(parent))
        #expect(try await store.message(parent)?.delegationNotified != true)

        x.f.observations[workerIndex].readiness = succeeds ? .ready : .draft
        release.continuation.yield(())
        release.continuation.finish()
        let result = await retry.result
        if succeeds {
            _ = try result.get()
            let record = try #require(try await store.message(parent)?.delegations?.first)
            #expect(record.workflowReport?.confirmed == true && record.issue == nil)
            _ = try await manager.handle(.init(id: "receipt", method: "orbie.workflows.start", params: retryParams), caller: caller)
            #expect(try await store.message(parent)?.delegations?.first == record)
            #expect(try await service.snapshot().runs.filter { $0.id == runID }.count == 1)
        } else {
            if case let .failure(error) = result {
                while let finished = await observations.next() {
                    if finished {
                        break
                    }
                }
                let record = try #require(try await store.message(parent)?.delegations?.first)
                #expect(record.workflowReport?.finished == true && record.workflowReport?.confirmed == false)
                #expect(record.workflowReport?.text == error.localizedDescription)
                #expect(try await service.snapshot().runs.isEmpty)
            } else {
                Issue.record("The blocked startup unexpectedly succeeded.")
            }
        }
        let archive = try await service.snapshot()
        let cold = AgentMessageStore(directory: x.f.root.appendingPathComponent("messages"))
        try await cold.reconcileWorkflowResults(archive, recovering: true)
        let restored = try #require(try await cold.messages([parent]).first)
        let actions = AgentMessagePresentation.make(restored, agentTitles: [:], offersGiveToOrbie: false).actions
        #expect(actions.contains { $0.id == "workflow-run:\(runID)" } == succeeds)
        #expect(restored.delegationReports.first?.finished == !succeeds)
        observer.cancel()
        try await observer.value
        try await x.f.cleanup()
    }
}

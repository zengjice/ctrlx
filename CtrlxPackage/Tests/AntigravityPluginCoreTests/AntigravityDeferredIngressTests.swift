import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import AntigravityPluginCore

private actor SettlingAntigravitySidecar: PluginCore {
    let arrival: AsyncStream<UInt64>.Continuation
    var waiting: [UInt64: CheckedContinuation<PluginEvent?, Never>] = [:]

    init(arrival: AsyncStream<UInt64>.Continuation) {
        self.arrival = arrival
    }

    func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
        let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
        guard payload?["hookEventName"] as? String == "Stop", let sequence = payload?["sourceSequence"] as? UInt64 else {
            return .init(pluginID: "antigravity", sessionID: "conversation", state: .working)
        }
        return await withCheckedContinuation { continuation in
            waiting[sequence] = continuation
            arrival.yield(sequence)
        }
    }

    func settle(_ sequence: UInt64, event: PluginEvent? = nil) {
        waiting.removeValue(forKey: sequence)?.resume(returning: event ?? .init(pluginID: "antigravity", sessionID: "conversation", state: .doneWorking(summary: "Final"), sourceSequence: sequence))
    }

    func initialize(_: PluginEnv, host _: any PluginHost) { }
    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
    func refreshProjects() { }
    func commandForLaunch(projectPath _: String) -> LaunchCommand? {
        nil
    }

    func install(configRoot _: String?) -> InstallResult {
        .alreadyInstalled
    }

    func uninstall(configRoot _: String?) { }
    func installStatus(configRoot _: String?) -> PluginInstallStatus {
        .notInstalled
    }

    func applySettings(_: Data) -> SettingsResult {
        .applied
    }

    func shutdown() { }
}

struct AntigravityDeferredIngressTests {
    private func frame(
        _ event: String,
        sequence: UInt64,
        reason: String = "NO_TOOL_CALL",
        conversationID: String? = nil,
        nativeTurnID: String? = nil
    ) throws -> IngressFrame {
        var payload: [String: Any] = [
            "hookEventName": event,
            "sourceSequence": sequence,
            "fullyIdle": true,
            "terminationReason": reason,
        ]
        if let conversationID {
            payload["conversationId"] = conversationID
        }
        if let nativeTurnID {
            payload["nativeTurnID"] = nativeTurnID
        }
        return try .init(
            pluginID: "antigravity",
            context: ["TMUX_PANE": "%1"],
            payload: JSONSerialization.data(withJSONObject: payload)
        )
    }

    @Test
    func oldToolHooksCannotReplaceTheNextQuestionForm() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        _ = try await core.deferIngress(frame("PreInvocation", sequence: 30), emit: { _ in })
        #expect(try await core.deferIngress(frame("PreToolUse", sequence: 10), emit: { _ in Issue.record("Late tool hook must be dropped") }))
        #expect(try await core.deferIngress(frame("PostToolUse", sequence: 20), emit: { _ in Issue.record("Late completion must be dropped") }))
        await core.shutdown()
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["NO_TOOL_CALL", "ERROR", "USER_CANCELED"])
    func aDeferredStopDoesNotBlockContinuationAndCannotEmitAfterItIsSuperseded(reason: String) async throws {
        let arrived = AsyncStream<UInt64>.makeStream()
        let emitted = AsyncStream<PluginEvent>.makeStream()
        defer { arrived.continuation.finish()
            emitted.continuation.finish()
        }
        let sidecar = SettlingAntigravitySidecar(arrival: arrived.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        var arrivals = arrived.stream.makeAsyncIterator()
        #expect(try await core.deferIngress(frame("Stop", sequence: 1, reason: reason), emit: { emitted.continuation.yield($0) }))
        #expect(await arrivals.next() == 1)
        let next = try frame("PreInvocation", sequence: 2)
        #expect(await core.deferIngress(next, emit: { emitted.continuation.yield($0) }) == false)
        #expect(await core.handleIngress(next)?.state == .working)
        #expect(try await core.deferIngress(frame("Stop", sequence: 3), emit: { emitted.continuation.yield($0) }))
        #expect(await arrivals.next() == 3)
        let failure = IngressFrame(pluginID: "antigravity", context: ["TMUX_PANE": "%1"], payload: Data(#"{"hookEventName":"Stop","sourceSequence":2,"fullyIdle":true,"terminationReason":"ERROR"}"#.utf8))
        #expect(await core.deferIngress(failure, emit: { emitted.continuation.yield($0) }) == false)
        await sidecar.settle(1)
        await sidecar.settle(3)
        var results = emitted.stream.makeAsyncIterator()
        #expect(await results.next()?.sourceSequence == 3)
        await core.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aQueuedNextTurnPreInvocationPreservesPriorTurnDeferredStopAsWorkflowOnlyAndSameTurnCancels() async throws {
        let arrived = AsyncStream<UInt64>.makeStream()
        actor EventBox {
            var events: [PluginEvent] = []
            func append(_ event: PluginEvent) { events.append(event) }
        }
        let emittedEvents = AsyncStream<PluginEvent>.makeStream()
        let deliveredBox = EventBox()
        defer {
            arrived.continuation.finish()
            emittedEvents.continuation.finish()
        }
        let sidecar = SettlingAntigravitySidecar(arrival: arrived.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        var arrivals = arrived.stream.makeAsyncIterator()
        let conversation = UUID().uuidString

        // 1. Queued manual input starts a distinct next turn (step-2) while step-0's Stop is still settling.
        #expect(try await core.deferIngress(
            frame("Stop", sequence: 1, conversationID: conversation, nativeTurnID: "step-0"),
            emit: { event in
                await deliveredBox.append(event)
                emittedEvents.continuation.yield(event)
            }
        ))
        #expect(await arrivals.next() == 1)

        let nextTurn = try frame("PreInvocation", sequence: 2, conversationID: conversation, nativeTurnID: "step-2")
        #expect(await core.deferIngress(nextTurn, emit: { emittedEvents.continuation.yield($0) }) == false)

        // Even if the sidecar settles with a full doneWorking + notification + question-clear event,
        // emitSettled must strip UI state/notifications/questions and deliver only Turn 1's workflow evidence.
        var fullStop = PluginEvent(
            pluginID: "antigravity",
            sessionID: conversation,
            state: .doneWorking(summary: "Turn 1 report"),
            notification: .init(title: "Antigravity CLI", body: "Turn 1 report", kind: .replyEnded),
            tmuxPane: "%1",
            workflow: .init(kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: "/fixture/transcript.jsonl", text: "Turn 1 report"),
            workflowBridgeVersion: 1,
            sourceSequence: 1
        )
        fullStop.allQuestionsResolved = true
        fullStop.resolvedQuestionIDs = ["\(conversation):step-2:q1"]
        await sidecar.settle(1, event: fullStop)

        for _ in 0..<50 {
            if await !deliveredBox.events.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let verified = try #require(await deliveredBox.events.first)
        #expect(verified.sourceSequence == 1)
        #expect(verified.workflow?.kind == .stopCandidate)
        #expect(verified.workflow?.nativeTurnID == "step-0")
        #expect(verified.workflow?.text == "Turn 1 report")
        #expect(verified.state == nil)
        #expect(verified.notification == nil)
        #expect(verified.allQuestionsResolved == nil)
        #expect(verified.resolvedQuestionIDs == nil)

        // 2. Same-turn hook continuation (step-2 -> step-2) must still cancel the prior Stop.
        #expect(try await core.deferIngress(
            frame("Stop", sequence: 10, conversationID: conversation, nativeTurnID: "step-2"),
            emit: { emittedEvents.continuation.yield($0) }
        ))
        #expect(await arrivals.next() == 10)
        #expect(try await core.deferIngress(
            frame("PreInvocation", sequence: 11, conversationID: conversation, nativeTurnID: "step-2"),
            emit: { emittedEvents.continuation.yield($0) }
        ) == false)
        #expect(try await core.deferIngress(
            frame("Stop", sequence: 12, conversationID: conversation, nativeTurnID: "step-2"),
            emit: { emittedEvents.continuation.yield($0) }
        ))
        #expect(await arrivals.next() == 12)
        await sidecar.settle(10)
        await sidecar.settle(12)
        var results = emittedEvents.stream.makeAsyncIterator()
        _ = await results.next() // consume sequence 1
        #expect(await results.next()?.sourceSequence == 12)
        await core.shutdown()
    }
}

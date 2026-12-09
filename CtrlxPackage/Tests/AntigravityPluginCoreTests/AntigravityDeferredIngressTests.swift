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

    func settle(_ sequence: UInt64) {
        waiting.removeValue(forKey: sequence)?.resume(returning: .init(pluginID: "antigravity", sessionID: "conversation", state: .doneWorking(summary: "Final"), sourceSequence: sequence))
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
    private func frame(_ event: String, sequence: UInt64, reason: String = "NO_TOOL_CALL") throws -> IngressFrame {
        try .init(pluginID: "antigravity", context: ["TMUX_PANE": "%1"], payload: JSONSerialization.data(withJSONObject: ["hookEventName": event, "sourceSequence": sequence, "fullyIdle": true, "terminationReason": reason]))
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
}

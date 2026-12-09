import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

struct AgentLocalRoundTimerTests {
    @Test @MainActor
    func telemetryExportsKeepTheLocalMeasurement() async {
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
        } operation: {
            let tmux = TmuxService()
            let manager = MirrorWindowManager(
                settings: AppSettings(),
                tmuxService: tmux,
                paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                editorSessionManager: EditorSessionManager()
            )
            manager.applyState(pluginID: "antigravity", sessionID: "a", state: .working, tmuxPane: "%1", projectPath: nil)
            manager.recordLocalRound(event(0, .submitted), runtimeID: "one")
            manager.recordLocalRound(event(0, .stopCandidate), runtimeID: "one")
            let duration = manager.paneStates["%1"]?.telemetry?.lastLocalRoundDurationMs
            #expect(duration != nil)
            manager.applyTelemetry(.init(tokensUsed: 42, lastTurnLatencyMs: 100), forClaudeSessionID: "a")
            #expect(manager.paneStates["%1"]?.telemetry?.lastLocalRoundDurationMs == duration)
            #expect(manager.paneStates["%1"]?.telemetry?.lastTurnLatencyMs == 100)
        }
    }

    private func event(_ index: Int, _ kind: PluginWorkflowEvent.Kind, conversation: String = "a", pending: Bool = false) -> PluginEvent {
        .init(pluginID: "antigravity", sessionID: conversation, state: kind == .submitted ? .working : .doneWorking(summary: nil), tmuxPane: "%1", workflow: .init(kind: kind, nativeTurnID: "step-\(index)", transcriptPath: "/private/fixture", text: "", hasPendingWork: pending))
    }

    @Test("Only one verified matching round is timed; API latency remains separate")
    func matchingRound() {
        var timer = AgentLocalRoundTimer()
        let start = ContinuousClock.now
        #expect(timer.observe(event(0, .submitted), runtimeID: "one", now: start) == nil)
        #expect(timer.observe(event(0, .submitted), runtimeID: "one", now: start.advanced(by: .seconds(1))) == nil)
        #expect(timer.observe(event(0, .stopCandidate, pending: true), runtimeID: "one", now: start.advanced(by: .seconds(2))) == nil)
        #expect(timer.observe(event(0, .stopCandidate), runtimeID: "one", now: start.advanced(by: .milliseconds(3_250))) == 3_250)
        #expect(timer.observe(event(0, .stopCandidate), runtimeID: "one", now: start.advanced(by: .seconds(5))) == nil)
    }

    @Test("Late events, new processes and conversation switches cannot borrow a timer")
    func ownershipAndOrdering() {
        var timer = AgentLocalRoundTimer()
        let start = ContinuousClock.now
        _ = timer.observe(event(0, .submitted), runtimeID: "one", now: start)
        _ = timer.observe(event(2, .submitted), runtimeID: "one", now: start.advanced(by: .seconds(1)))
        #expect(timer.observe(event(0, .interrupted), runtimeID: "one", now: start.advanced(by: .seconds(2))) == nil)
        #expect(timer.observe(event(2, .failed), runtimeID: "one", now: start.advanced(by: .seconds(3))) == 2_000)
        _ = timer.observe(event(3, .submitted), runtimeID: "one", now: start)
        #expect(timer.observe(event(3, .stopCandidate), runtimeID: "two", now: start.advanced(by: .seconds(5))) == nil)
        _ = timer.observe(event(4, .submitted), runtimeID: "two", now: start)
        #expect(timer.observe(event(4, .stopCandidate, conversation: "b"), runtimeID: "two", now: start.advanced(by: .seconds(5))) == nil)
    }

    @Test("A completion before its delayed submission and removed panes produce no invented duration")
    func missingStartAndPruning() {
        var timer = AgentLocalRoundTimer()
        _ = timer.observe(event(0, .stopCandidate), runtimeID: "one")
        _ = timer.observe(event(0, .submitted), runtimeID: "one")
        #expect(timer.observe(event(0, .stopCandidate), runtimeID: "one") == nil)
        _ = timer.observe(event(2, .submitted), runtimeID: "one")
        timer.retain(panes: [])
        #expect(timer.observe(event(2, .stopCandidate), runtimeID: "one") == nil)
    }
}

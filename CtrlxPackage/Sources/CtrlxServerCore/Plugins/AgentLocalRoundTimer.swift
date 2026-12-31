import CtrlxNetworking
import Foundation

/// Host receipt time, independent of native API latency. Only called after
/// kernel process and conversation validation in withCurrentPluginEvent.
package struct AgentLocalRoundTimer {
    private struct Round {
        package let runtime: String
        package let conversation: String
        package let index: Int
        package let started: ContinuousClock.Instant?
        package var finished = false
    }

    private var rounds: [String: Round] = [:]

    package mutating func observe(_ event: PluginEvent, runtimeID: String, now: ContinuousClock.Instant = .now) -> Int? {
        guard
            event.pluginID == "antigravity", let pane = event.tmuxPane, let turn = event.workflow,
            turn.nativeTurnID.hasPrefix("step-"), let index = Int(turn.nativeTurnID.dropFirst(5)), index >= 0 else { return nil }
        let submitted = turn.kind == .submitted
        if !submitted {
            guard case .doneWorking = event.state, !turn.hasPendingWork else { return nil }
        }
        let previous = rounds[pane]
        let sameConversation = previous?.runtime == runtimeID && previous?.conversation == event.sessionID
        if sameConversation, let previous, index < previous.index {
            return nil
        }
        if !sameConversation || previous?.index != index {
            rounds[pane] = Round(runtime: runtimeID, conversation: event.sessionID, index: index, started: submitted ? now : nil, finished: !submitted)
            return nil
        }
        guard !submitted, var round = rounds[pane], !round.finished else { return nil }
        round.finished = true
        rounds[pane] = round
        guard let start = round.started else { return nil }
        let elapsed = start.duration(to: now).components
        let (seconds, overflow) = elapsed.seconds.multipliedReportingOverflow(by: 1_000)
        guard !overflow else { return nil }
        let (milliseconds, additionOverflow) = seconds.addingReportingOverflow(elapsed.attoseconds / 1_000_000_000_000_000)
        return additionOverflow || milliseconds < 0 ? nil : Int(exactly: milliseconds)
    }

    package mutating func retain(panes: Set<String>) {
        rounds = rounds.filter { panes.contains($0.key) }
    }
}

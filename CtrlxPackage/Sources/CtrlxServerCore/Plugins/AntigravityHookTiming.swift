import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Diagnostic context only; it never supplies Agent identity or acceptance evidence.
package struct AntigravityHookTiming: Sendable {
    @TaskLocal package static var current: AntigravityHookTiming?

    package enum Stage: String {
        case received
        case enqueued
        case processing
        case unavailable
        case ignored
        case translated
        case deferred
        case deferredReady = "deferred_ready"
        case rejected, dispatched
        case stateApplied = "state_applied"
        case stateRejected = "state_rejected"
    }

    private struct Payload: Decodable {
        package let conversationId: UUID
        package let hookEventName: String
        package let sourceSequence: UInt64
        package let hookStartedAtUnixMs: Int64?
        package let hookSentAtUnixMs: Int64?
    }

    private struct Record: Encodable {
        package let sequence: UInt64
        package let conversation: String
        package let pane: String
        package let hook: String
        package let stage: String
        package let unix_ms: Int64
        package let host_elapsed_ms: Int64
        package let hook_started_unix_ms: Int64?
        package let hook_sent_unix_ms: Int64?
        package let state: String?
    }

    private let payload: Payload
    private let pane: String
    private let received: ContinuousClock.Instant
    private let receivedAt: Date
    private let log: @Sendable (LogLine) -> Void

    package init?(frame: IngressFrame, received: ContinuousClock.Instant, receivedAt: Date, log: @escaping @Sendable (LogLine) -> Void) {
        guard
            frame.pluginID == "antigravity", let pane = frame.tmuxPane,
            pane.count <= 21, pane.first == "%", !pane.dropFirst().isEmpty, pane.dropFirst().allSatisfy(\.isNumber),
            let payload = try? JSONDecoder().decode(Payload.self, from: frame.payload), payload.sourceSequence > 0,
            ["SessionStart", "PreInvocation", "PostInvocation", "Stop", "PreToolUse", "PostToolUse"].contains(payload.hookEventName)
        else { return nil }
        self.payload = payload
        self.pane = pane
        self.received = received
        self.receivedAt = receivedAt
        self.log = log
    }

    package func record(_ stage: Stage, state: AgentState? = nil) {
        let duration = received.duration(to: .now).components
        let stateName: String? = state.map {
            switch $0 {
            case .working: "working"
            case .idle: "idle"
            case .doneWorking: "doneWorking"
            case .awaitingPermission: "awaitingPermission"
            case .awaitingReplies: "awaitingReplies"
            case .awaitingPlanApproval: "awaitingPlanApproval"
            }
        }
        let record = Record(
            sequence: payload.sourceSequence, conversation: payload.conversationId.uuidString.lowercased(), pane: pane,
            hook: payload.hookEventName, stage: stage.rawValue,
            unix_ms: Int64((stage == .received ? receivedAt : Date()).timeIntervalSince1970 * 1_000),
            host_elapsed_ms: stage == .received ? 0 : duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000,
            hook_started_unix_ms: payload.hookStartedAtUnixMs, hook_sent_unix_ms: payload.hookSentAtUnixMs, state: stateName
        )
        guard let data = try? JSONEncoder().encode(record) else { return }
        log(.init(level: .info, message: "hook_timing " + String(decoding: data, as: UTF8.self)))
    }
}

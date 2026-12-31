@testable import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Synchronization
import Testing
@testable import CtrlxServerCore

struct AntigravityHookTimingTests {
    private let conversation = UUID()

    private func frame(plugin: String = "antigravity", pane: String = "%114", extra: [String: Any] = [:]) throws -> IngressFrame {
        var payload: [String: Any] = [
            "conversationId": conversation.uuidString,
            "sourceSequence": 42,
            "hookEventName": "PreInvocation",
            "input": "private-prompt-canary",
            "transcriptPath": "/private/path-canary",
        ]
        payload.merge(extra) { _, new in new }
        return try .init(pluginID: plugin, context: ["TMUX_PANE": pane], payload: JSONSerialization.data(withJSONObject: payload))
    }

    @Test(arguments: ["PreInvocation", "PreToolUse", "PostToolUse"])
    func oldHooksStillGetHostTimingWithoutLoggingContents(hook: String) throws {
        let logs = Mutex<[LogLine]>([])
        let received = Date(timeIntervalSince1970: 1_800_000_000)
        let context = try AntigravityHookTiming(frame: frame(extra: ["hookEventName": hook]), received: .now, receivedAt: received, log: { line in
            logs.withLock { $0.append(line) }
        })
        let timing = try #require(context)
        timing.record(.received)
        timing.record(.stateApplied, state: .doneWorking(summary: "private-answer-canary"))
        let records = try logs.withLock { lines in
            try lines.map { line in
                #expect(!line.message.contains("private"))
                return try #require(JSONSerialization.jsonObject(with: Data(line.message.dropFirst("hook_timing ".count).utf8)) as? [String: Any])
            }
        }
        #expect(records[0]["unix_ms"] as? Int64 == 1_800_000_000_000)
        #expect(records[0]["host_elapsed_ms"] as? Int == 0)
        #expect(records[0]["hook_started_unix_ms"] == nil)
        #expect(records[1]["state"] as? String == "doneWorking")
        #expect(records.allSatisfy { $0["conversation"] as? String == conversation.uuidString.lowercased() })
    }

    @Test(arguments: ["foreign", "pane", "event", "conversation", "sequence", "timestamp"])
    func invalidMetadataDoesNotBecomeDiagnosticText(kind: String) throws {
        let extra: [String: Any] = switch kind {
        case "event": ["hookEventName": "private-event-canary"]
        case "conversation": ["conversationId": "private-conversation-canary"]
        case "sequence": ["sourceSequence": true]
        case "timestamp": ["hookStartedAtUnixMs": "private-token-canary"]
        default: [:]
        }
        let frame = try frame(plugin: kind == "foreign" ? "codex" : "antigravity", pane: kind == "pane" ? "private-pane-canary" : "%114", extra: extra)
        #expect(AntigravityHookTiming(frame: frame, received: .now, receivedAt: Date(), log: { _ in Issue.record("Invalid metadata must not be logged") }) == nil)
    }

    @Test
    func rejectedEventsAreRecordedWithoutApplyingState() async throws {
        let logs = Mutex<[LogLine]>([])
        let context = try AntigravityHookTiming(frame: frame(), received: .now, receivedAt: Date(), log: { line in
            logs.withLock { $0.append(line) }
        })
        let timing = try #require(context)
        let dispatcher = PluginEventDispatcher(onState: { _, _, _, _, _, _ in
            Issue.record("Rejected events must not reach the state sink")
        }, withCurrentEvent: { _, _, _, _ in false })
        await AntigravityHookTiming.$current.withValue(timing) {
            await dispatcher.dispatch(.init(pluginID: "antigravity", sessionID: conversation.uuidString, state: .working))
        }
        #expect(logs.withLock { $0.count == 1 && $0[0].message.contains("\"stage\":\"rejected\"") })
        #expect(AntigravityHookTiming.current == nil)
    }
}

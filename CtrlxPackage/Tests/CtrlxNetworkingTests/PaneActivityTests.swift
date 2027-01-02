import Foundation
import Testing
@testable import CtrlxNetworking

@Suite("Pane task activity compatibility")
struct PaneActivityTests {
    @Test("A full snapshot sends task activity at whole-second precision")
    func roundTrip() throws {
        let activity = Date(timeIntervalSince1970: 1_234.999)
        let snapshot = SessionStateMessage(pairId: "", paneStates: [
            "%1": PaneState(paneId: "%1", sessionName: "work", lastAgentActivityAt: activity),
        ]).withPairId("host")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(SessionStateMessage.self, from: encoder.encode(snapshot))
        #expect(decoded.pairId == "host")
        #expect(decoded.paneStates["%1"]?.lastAgentActivityAt == Date(timeIntervalSince1970: 1_234))
    }

    @Test("An older Host snapshot decodes without fabricating task activity")
    func decodesLegacySnapshot() throws {
        let pane = PaneState(
            paneId: "%1", sessionName: "work",
            agentSession: AgentSession(paneId: "%1", state: .idle),
            lastAgentActivityAt: Date(timeIntervalSince1970: 1_234)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(pane)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "lastAgentActivityAt")
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(PaneState.self, from: legacy)
        #expect(decoded.lastAgentActivityAt == nil)
        #expect(decoded.lastPaneInteractionAtMs == nil)
        #expect(decoded.lastPaneInteractionAt == nil)
        #expect(decoded.sessionName == "work")
        #expect(decoded.agentSession?.state == .idle)
    }

    @Test("Per-pane interaction timestamps retain millisecond precision across ISO8601 JSON round-trip")
    func paneInteractionMillisecondRoundTrip() throws {
        let first = Date(timeIntervalSince1970: 1_760_000_100.125)
        let second = Date(timeIntervalSince1970: 1_760_000_100.875)
        let snapshot = SessionStateMessage(pairId: "host", paneStates: [
            "%1": PaneState(paneId: "%1", sessionName: "work", lastPaneInteractionAt: first),
            "%2": PaneState(paneId: "%2", sessionName: "work", lastPaneInteractionAt: second),
        ])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(SessionStateMessage.self, from: encoder.encode(snapshot))
        let decodedFirst = try #require(decoded.paneStates["%1"]?.lastPaneInteractionAt)
        let decodedSecond = try #require(decoded.paneStates["%2"]?.lastPaneInteractionAt)
        #expect(decoded.paneStates["%1"]?.lastPaneInteractionAtMs == 1_760_000_100_125)
        #expect(decoded.paneStates["%2"]?.lastPaneInteractionAtMs == 1_760_000_100_875)
        #expect(decodedSecond > decodedFirst)
    }
}

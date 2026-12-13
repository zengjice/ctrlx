import CtrlxPluginProtocol
import Foundation
import Testing

struct AgentTranscriptJSONRecordTests {
    @Test(arguments: [false, true])
    func generatedImageResultsDoNotConsumeVerificationBudget(resultFirst: Bool) throws {
        let metadata = #""type":"Extension","kind":"image_gen.generation","id":"image","status":"completed""#
        let result = #""result":""# + String(repeating: "A", count: 3 * 1_024 * 1_024) + #"""#
        let item = resultFirst ? result + "," + metadata : metadata + "," + result
        let bytes = Data((#"{"payload":{"item":{"# + item + #"},"type":"item_completed","turn_id":"current"},"type":"event_msg"}"#).utf8)
        var record = AgentTranscriptJSONRecord()
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + 65_536, bytes.count)
            try record.append(bytes[offset..<end])
            #expect(record.retained.count < 1_024)
            offset = end
        }
        let value = try #require(JSONSerialization.jsonObject(with: record.finish()) as? [String: Any])
        let payload = try #require(value["payload"] as? [String: Any])
        let projected = try #require(payload["item"] as? [String: String])
        #expect(projected["id"] == "image" && projected["status"] == "completed" && projected["result"] == "")
        #expect(value["type"] as? String == "event_msg" && payload["turn_id"] as? String == "current")
    }

    @Test(arguments: [false, true])
    func toolResultProjectionIsScopedToVerificationAndExactPath(history: Bool) throws {
        var record = AgentTranscriptJSONRecord(retainToolResults: history)
        let bytes = Data(#"{"result":"root","payload":{"result":"payload","last_agent_message":"Final  answer","item":{"result":"工具输出  text","failure":"Failed"}},"other":{"item":{"result":"unrelated"}}}"#.utf8)
        for byte in bytes {
            try record.append(Data([byte])[...])
        }
        let value = try #require(JSONSerialization.jsonObject(with: record.finish()) as? [String: Any])
        let payload = try #require(value["payload"] as? [String: Any])
        let item = try #require(payload["item"] as? [String: String])
        #expect(item["result"] == (history ? "工具输出  text" : ""))
        #expect(item["failure"] == "Failed")
        #expect(payload["last_agent_message"] as? String == "Final  answer")
        #expect(payload["result"] as? String == "payload" && value["result"] as? String == "root")
        #expect((value["other"] as? [String: [String: String]])?["item"]?["result"] == "unrelated")
    }

    @Test(arguments: [Data(#"bad\x"#.utf8), Data(#"\uZZZZ"#.utf8), Data([1]), Data([0xC0, 0xAF]), Data([0xF0, 0x28, 0x8C, 0xBC]), Data([0xE4])])
    func discardedToolResultsStillValidateJSONStrings(invalid: Data) throws {
        #expect(throws: (any Error).self) {
            var record = AgentTranscriptJSONRecord()
            try record.append(Data(#"{"payload":{"item":{"result":""#.utf8)[...])
            try record.append(Data(repeating: 65, count: 65_536)[...])
            for byte in invalid {
                try record.append(Data([byte])[...])
            }
            try record.append(Data(#""}}}"#.utf8)[...])
            _ = try JSONSerialization.jsonObject(with: record.finish())
        }
    }
}

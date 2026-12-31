@testable import CtrlxCore
import AntigravityPluginCore
import ClaudeCodePluginCore
import CodexPluginCore
import ConcurrencyExtras
import CoreGraphics
import CryptoKit
import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import ImageIO
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentWorkflowTranscriptFileTests {
    @Test(arguments: ["guardian_history", "replacement_history", "retained_context"], [false, true])
    func archivedCodexContextIsStreamedWithoutRetainingText(field: String, metadataOnly: Bool) throws {
        var record = AgentWorkflowTranscriptRecord(turnMetadataOnly: metadataOnly, retainSubmissionText: metadataOnly)
        // Payload precedes type, and archived text crosses many chunk boundaries.
        try record.append(Data((#"{"payload":{""# + field + #"":[{"text":""#).utf8)[...])
        let chunk = Data(String(repeating: "历史 output \\n", count: 4_096).utf8)
        for _ in 0..<64 {
            try record.append(chunk[...])
            #expect(record.retained.count < 1_024)
        }
        try record.append(Data(#""}]},"type":"compacted"}"#.utf8)[...])
        let value = try #require(JSONSerialization.jsonObject(with: record.finish()) as? [String: Any])
        #expect(value["type"] as? String == "compacted")
        let payload = try #require(value["payload"] as? [String: Any])
        #expect((payload[field] as? [[String: String]])?.first?["text"] == "")
    }

    @Test(arguments: [false, true])
    func codexCompactionDoesNotBlockSubmissionOrFinalReply(payloadFirst: Bool) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-compaction-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: path) }
        let submittedAt = Date(timeIntervalSince1970: 1_800_000_001)
        let prompt = "Verify this task"
        let answer = "最终回答\nKeep the complete output, including  two spaces."
        let payload: [String: Any] = [
            "message": "Context compacted",
            "guardian_history": [["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "current", "last_agent_message": String(repeating: "Obsolete answer ", count: 300_000)]]],
            "replacement_history": [["role": "user", "content": prompt]],
            "retained_context": ["text": "Old context"],
        ]
        var compaction = Data((payloadFirst ? #"{"payload":"# : #"{"type":"compacted","payload":"#).utf8)
        try compaction.append(JSONSerialization.data(withJSONObject: payload))
        compaction.append(Data((payloadFirst ? #", "type":"compacted"}"# : "}").utf8))
        #expect(compaction.count > 4 * 1_024 * 1_024)
        var bytes = Data()
        for record: [String: Any] in [
            ["type": "session_meta", "payload": ["id": "session"]],
            ["type": "event_msg", "timestamp": submittedAt.formatted(.iso8601), "payload": ["type": "task_started", "turn_id": "current"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": prompt]]]],
        ] {
            try bytes.append(JSONSerialization.data(withJSONObject: record) + Data([10]))
        }
        bytes.append(compaction + Data([10]))
        try bytes.append(JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "current", "last_agent_message": answer]]) + Data([10]))
        try bytes.write(to: path)
        let parser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "current")
        #expect(try await outcome(path, parser: parser) == .succeeded(answer))
        let reader = try AgentWorkflowTranscriptFile(path: path.path, parser: parser)
        let proof = try #require(await reader.findSubmission(prompt: prompt, notBefore: submittedAt.addingTimeInterval(-1), path: path.path))
        #expect(proof.turn.nativeTurnID == "current")
        // Recovery uses an independent result reader after submission discovery.
        let recovery = try AgentWorkflowTranscriptFile(path: path.path, parser: parser)
        let result = try #require(await recovery.verifiedOutcome(for: proof, hasStop: true))
        #expect(result.0 == .succeeded(answer))
        #expect(result.1.isCurrent && !result.1.hasPartialRecord)
    }

    @Test
    func archivedContextStillValidatesStringsAndPreservesOtherFields() throws {
        let input = Data(#"{"payload":{"guardian_history":[{"text":"old"}],"last_agent_message":"Current  answer","content":[{"text":"Current input"}]},"guardian_history":"Ordinary field"}"#.utf8)
        var record = AgentWorkflowTranscriptRecord()
        try record.append(input[...])
        let value = try #require(JSONSerialization.jsonObject(with: record.finish()) as? [String: Any])
        let payload = try #require(value["payload"] as? [String: Any])
        #expect(payload["last_agent_message"] as? String == "Current  answer")
        #expect((payload["content"] as? [[String: String]])?.first?["text"] == "Current input")
        #expect(value["guardian_history"] as? String == "Ordinary field")
        for invalid in [Data(#"bad\x"#.utf8), Data([0xC0, 0xAF]), Data([0xF0, 0x28, 0x8C, 0xBC]), Data([1])] {
            #expect(throws: (any Error).self) {
                var invalidRecord = AgentWorkflowTranscriptRecord()
                try invalidRecord.append(Data(#"{"payload":{"guardian_history":""#.utf8)[...])
                for byte in invalid {
                    try invalidRecord.append(Data([byte])[...])
                }
                try invalidRecord.append(Data(#""},"type":"compacted"}"#.utf8)[...])
                _ = try JSONSerialization.jsonObject(with: invalidRecord.finish())
            }
        }
        #expect(throws: AgentWorkflowError.self) {
            var oversized = AgentWorkflowTranscriptRecord()
            try oversized.append(Data(#"{"payload":{"last_agent_message":""#.utf8)[...])
            try oversized.append(Data(repeating: 65, count: 2 * 1_024 * 1_024)[...])
        }
    }

    @Test
    func nativeTreeSubmissionMetadataRetainsIdentityAndMessageRole() throws {
        var record = AgentWorkflowTranscriptRecord(turnMetadataOnly: true, retainSubmissionText: true)
        let input = Data(#"{"type":"message","id":"input-id","parentId":"parent-id","message":{"role":"user","content":[{"type":"text","text":"Exact task"}]}}"#.utf8)
        try record.append(input[...])
        let result = try #require(JSONSerialization.jsonObject(with: record.finish()) as? [String: Any])
        #expect(result["id"] as? String == "input-id")
        #expect(result["parentId"] as? String == "parent-id")
        let message = try #require(result["message"] as? [String: Any])
        #expect(message["role"] as? String == "user")
        #expect((message["content"] as? [[String: String]])?.first?["text"] == "Exact task")
    }

    @Test
    func originalSubmissionDiscoveryStopsBeforeUnrelatedFutureInput() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-original-submission-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let submittedAt = Date(timeIntervalSince1970: 1_800_000_001)
        let prompt = "原始任务\n[CtrlX workflow invocation: example]"
        let records: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": "session"]],
            ["type": "event_msg", "timestamp": submittedAt.formatted(.iso8601), "payload": ["type": "task_started", "turn_id": "original"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": prompt]]]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "original", "last_agent_message": "Original answer"]],
            ["type": "event_msg", "timestamp": submittedAt.addingTimeInterval(10).formatted(.iso8601), "payload": ["type": "task_started", "turn_id": "later"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": String(repeating: "x", count: 3 * 1_024 * 1_024)]]]],
        ]
        try records.reduce(into: Data()) { try $0.append(JSONSerialization.data(withJSONObject: $1) + Data([10])) }.write(to: file)
        let reader = try AgentWorkflowTranscriptFile(path: file.path, parser: CodexWorkflowTranscript(conversationID: "session", nativeTurnID: ""))
        let proof = try #require(await reader.findSubmission(prompt: prompt, notBefore: submittedAt.addingTimeInterval(-1), path: file.path))
        #expect(proof.turn.nativeTurnID == "original" && proof.nativeStart?.nextOffset != nil)
        #expect(await reader.bytesRead < 256 * 1_024)
    }

    private func png() throws -> Data {
        var seed: UInt32 = 42
        let pixels = Data((0..<(900 * 900 * 4)).map { _ -> UInt8 in
            seed = 1_664_525 &* seed &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: seed >> 24)
        })
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        let image = try #require(CGImage(
            width: 900, height: 900, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 900 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func outcome(_ url: URL, parser: any AgentWorkflowTranscriptParser) async throws -> AgentWorkflowTranscriptOutcome? {
        let reader = try AgentWorkflowTranscriptFile(path: url.path, parser: parser)
        while true {
            let poll = try await reader.poll()
            if let result = poll.outcome {
                return result
            }
            if poll.reachedEnd {
                return nil
            }
        }
    }

    @Test
    func activityDrainReusesUnchangedIncompleteFileWithoutReadingAnyBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-activity-drain-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let transcript = root.appendingPathComponent("native.jsonl")
        let full = Data("""
        {"type":"session_meta","payload":{"id":"session"}}
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"current"}}
        {"type":"event_msg","payload":{"type":"item_completed","turn_id":"current","item":{"id":"first","type":"ImageView"}}}
        {"type":"event_msg","payload":{"type":"item_completed","turn_id":"current","item":{"id":"last","type":"ImageView"}}}

        """.utf8)
        let partial = Data(full.dropLast(8))
        try partial.write(to: transcript)
        var parser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "current")
        parser.captureActivity()
        let reader = try AgentWorkflowTranscriptFile(path: transcript.path, parser: parser)
        let first = try await reader.drainActivity()
        #expect(!first.isComplete && first.entries.map(\.id) == ["first"])
        #expect(await reader.bytesRead == partial.count)

        let retryReader = try AgentWorkflowTranscriptFile(path: transcript.path, parser: parser)
        let retry = try await retryReader.drainActivity(reusing: first)
        #expect(!retry.isComplete && retry.entries == first.entries)
        #expect(await retryReader.bytesRead == 0)

        try full.write(to: transcript)
        let completedReader = try AgentWorkflowTranscriptFile(path: transcript.path, parser: parser)
        let completed = try await completedReader.drainActivity(reusing: retry)
        #expect(completed.isComplete && completed.entries.map(\.id) == ["first", "last"])
        #expect(await completedReader.bytesRead == full.count)
    }

    @Test(arguments: ["codex", "claude"])
    func legalPNGAndOldImageRecordsDoNotBlockCurrentResult(plugin: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-large-image-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try png()
        #expect(image.count > 1_600_000 && image.count < 20 * 1_024 * 1_024)
        let file = root.appendingPathComponent("image.png")
        try image.write(to: file)
        let metadata = AgentWorkflowAttachment(
            id: UUID(), name: "image.png", mediaType: "image/png", byteCount: Int64(image.count),
            sha256: SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()
        )
        try await AgentWorkflowAttachmentReader().validate([.init(attachment: metadata, url: file)])
        let encoded = image.base64EncodedString()
        var records: [[String: Any]] = []
        let parser: any AgentWorkflowTranscriptParser
        if plugin == "codex" {
            parser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "current")
            records = [
                ["type": "session_meta", "payload": ["id": "session"]],
                ["type": "response_item", "payload": ["type": "function_call_output", "output": [["type": "input_image", "image_url": "data:image/png;base64," + encoded]]]],
                ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "old", "last_agent_message": "Old result"]],
                ["type": "event_msg", "payload": ["type": "user_message", "images": ["data:image/png;base64," + encoded]]],
                ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "current", "last_agent_message": "Final"]],
            ]
        } else {
            parser = ClaudeWorkflowTranscript(conversationID: "session", nativeTurnID: "current", prompt: "Review", candidate: "Final")
            let block: [String: Any] = ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": encoded]]
            records = [
                ["type": "user", "uuid": "old-user", "promptId": "old", "message": ["content": [block]]],
                ["type": "user", "uuid": "current-user", "promptId": "current", "message": ["content": [block, block]]],
                ["type": "assistant", "uuid": "assistant", "parentUuid": "current-user", "message": ["id": "answer", "stop_reason": "end_turn", "content": [["type": "text", "text": "Final"]]]],
                ["type": "system", "uuid": "summary", "parentUuid": "assistant", "subtype": "stop_hook_summary", "hookErrors": [], "hookAdditionalContext": [], "preventedContinuation": false, "stopReason": ""],
            ].map { $0.merging(["sessionId": "session", "isSidechain": false]) { value, _ in value } }
        }
        let transcript = root.appendingPathComponent("native.jsonl")
        var bytes = Data()
        for record in records {
            // Sorted keys place the image before Claude's prompt/session IDs.
            try bytes.append(JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]))
            bytes.append(10)
        }
        try bytes.write(to: transcript)
        #expect(try await outcome(transcript, parser: parser) == .succeeded("Final"))
    }

    @Test(arguments: ["codex", "claude"])
    func skipsOldOversizedTextAndRetainsPartialCurrentRecord(plugin: String) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-turn-offset-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: path) }
        let turn = "current-native-turn"
        var bytes = Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"session\"}}\n".utf8)
        // Historical tool output exceeds the parser's retained-record budget.
        bytes.append(Data("{\"old\":\"".utf8))
        bytes.append(Data(repeating: 120, count: 3 * 1_024 * 1_024))
        bytes.append(Data("\"}\n".utf8))
        let parser: any AgentWorkflowTranscriptParser
        let current: Data
        let completion: Data
        if plugin == "codex" {
            parser = CodexWorkflowTranscript(conversationID: "session", nativeTurnID: turn)
            current = Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\",\"turn_id\":\"\(turn)\"}}\n".utf8)
            completion = Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"\(turn)\",\"last_agent_message\":\"Final\"}}\n".utf8)
        } else {
            parser = ClaudeWorkflowTranscript(conversationID: "session", nativeTurnID: turn, prompt: "Review", candidate: "")
            current = Data("{\"type\":\"user\",\"sessionId\":\"session\",\"isSidechain\":false,\"uuid\":\"u\",\"promptId\":\"\(turn)\"}\n".utf8)
            completion = Data((
                "{\"type\":\"assistant\",\"sessionId\":\"session\",\"isSidechain\":false,\"uuid\":\"a\",\"parentUuid\":\"u\",\"message\":{\"id\":\"m\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"Final\"}]}}\n" +
                    "{\"type\":\"system\",\"sessionId\":\"session\",\"isSidechain\":false,\"uuid\":\"s\",\"parentUuid\":\"a\",\"subtype\":\"stop_hook_summary\",\"hookErrors\":[],\"hookAdditionalContext\":[],\"preventedContinuation\":false,\"stopReason\":\"\"}\n"
            ).utf8)
        }
        // A native ID straddles the reader's 64 KiB boundary.
        let markerIndex = try #require(current.range(of: Data(turn.utf8))).lowerBound
        let padding = (64 * 1_024 - (bytes.count + markerIndex + 4) % (64 * 1_024)) % (64 * 1_024)
        if padding > 0 {
            bytes.append(Data(repeating: 32, count: padding - 1))
            bytes.append(10)
        }
        bytes.append(current.dropLast(3))
        try bytes.write(to: path)
        let reader = try AgentWorkflowTranscriptFile(path: path.path, parser: parser)
        while try await !reader.poll().reachedEnd { }
        let writer = try FileHandle(forWritingTo: path)
        try writer.seekToEnd()
        try writer.write(contentsOf: current.suffix(3) + completion)
        try writer.close()
        // Read completion before the Stop callback, then reuse its evidence.
        while try await !reader.poll().reachedEnd { }
        await reader.updateCandidate("Final")
        #expect(try await reader.poll().outcome == .succeeded("Final"))
        #expect(try await reader.poll().reachedEnd)
    }

    @Test(arguments: [false, true])
    func largeStartRecordSharesPollBudgetAndIsNotParsedTwice(markerAtEnd: Bool) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-start-budget-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: path) }
        // A quoted ID must not select an unrelated record or discard the next
        // record's bytes when both occur in the same chunk.
        try Data(#"{"text":"quoted native-turn-identifier"}"#.utf8).write(to: path)
        let writer = try FileHandle(forWritingTo: path)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data([10]))
        let identity = #""type":"user","sessionId":"session","isSidechain":false,"uuid":"user","promptId":"native-turn-identifier""#
        let image = #""message":{"content":[{"type":"image","source":{"type":"base64","data":""#
        try writer.write(contentsOf: Data(("{" + (markerAtEnd ? "" : identity + ",") + image).utf8))
        var remaining = (20 * 1_024 * 1_024 + 2) / 3 * 4
        let chunk = Data(repeating: 65, count: 64 * 1_024)
        while remaining > 0 {
            let count = min(remaining, chunk.count)
            try writer.write(contentsOf: chunk.prefix(count))
            remaining -= count
        }
        try writer.write(contentsOf: Data((#""}}]}"# + (markerAtEnd ? "," + identity : "") + "}\n").utf8))
        for record: [String: Any] in [
            ["type": "assistant", "uuid": "answer", "parentUuid": "user", "message": ["id": "message", "stop_reason": "end_turn", "content": [["type": "text", "text": "Final"]]]],
            ["type": "system", "uuid": "summary", "parentUuid": "answer", "subtype": "stop_hook_summary", "hookErrors": [], "hookAdditionalContext": [], "preventedContinuation": false, "stopReason": ""],
        ] {
            try writer.write(contentsOf: JSONSerialization.data(withJSONObject: record.merging(["sessionId": "session", "isSidechain": false]) { value, _ in value }))
            try writer.write(contentsOf: Data([10]))
        }
        let size = try writer.offset()
        try writer.close()
        let reader = try AgentWorkflowTranscriptFile(path: path.path, parser: ClaudeWorkflowTranscript(
            conversationID: "session", nativeTurnID: "native-turn-identifier", prompt: "Review", candidate: ""
        ))
        var result: AgentWorkflowTranscriptOutcome?
        for index in 0..<128 {
            let before = await reader.bytesRead
            let poll = try await reader.poll()
            #expect(await reader.bytesRead - before <= 1_024 * 1_024)
            if index == 2 {
                // Stop can update the candidate between bounded polls, while
                // the large user record is still incomplete.
                await reader.updateCandidate("Final")
            }
            if let outcome = poll.outcome {
                result = outcome
                break
            }
            if poll.reachedEnd {
                break
            }
        }
        #expect(result == .succeeded("Final"))
        // A late marker requires one byte scan then one streamed parse. An
        // early marker can reuse the buffered prefix and read the record once.
        #expect(await reader.bytesRead <= size * (markerAtEnd ? 2 : 1) + 64 * 1_024)
    }

    @Test
    func locatingTurnStillRequiresMatchingCodexSessionHeader() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-wrong-session-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: path) }
        try Data((
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"other\"}}\n" +
                "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"current\",\"last_agent_message\":\"Wrong\"}}\n"
        ).utf8).write(to: path)
        #expect(try await outcome(path, parser: CodexWorkflowTranscript(conversationID: "session", nativeTurnID: "current")) == nil)
    }

    @Test
    func mediaPayloadIsStreamedWithoutRetainingIt() throws {
        var record = AgentWorkflowTranscriptRecord()
        try record.append(Data(#"{"message":{"content":["#.utf8)[...])
        for index in 0..<32 {
            if index != 0 {
                try record.append(Data(",".utf8)[...])
            }
            try record.append(Data(#"{"source":{"data":""#.utf8)[...])
            // One maximum-sized Base64 image and 31 smaller images. Feed in
            // chunks, including escaped slashes split across chunk boundaries.
            let count = index == 0 ? (20 * 1_024 * 1_024 + 2) / 3 * 4 : 4
            let chunk = Data(repeating: 65, count: 64 * 1_024)
            var left = count
            while left > 0 {
                let size = min(left, chunk.count)
                try record.append(chunk.prefix(size))
                left -= size
            }
            try record.append(Data([92])[...])
            try record.append(Data(#"/","type":"base64"}}"#.utf8)[...])
            #expect(record.retained.count < 8_192)
        }
        try record.append(Data(#"]},"promptId":"current","uuid":"after-images"}"#.utf8)[...])
        let value = try #require(JSONSerialization.jsonObject(with: record.finish()) as? [String: Any])
        #expect(value["uuid"] as? String == "after-images")
        #expect(value["promptId"] as? String == "current")
    }

    @Test
    func ordinaryURLsAndTextArePreservedAndMalformedMediaIsRejected() throws {
        let input = Data(#"{"image_url":"https://example.test/image.png","payload":{"text":"quote: \" and slash: \\"},"source":{"data":"AA\/AA=="}}"#.utf8)
        var record = AgentWorkflowTranscriptRecord()
        for byte in input {
            try record.append(Data([byte])[...])
        }
        let value = try #require(JSONSerialization.jsonObject(with: record.finish()) as? [String: Any])
        #expect(value["image_url"] as? String == "https://example.test/image.png")
        #expect((value["payload"] as? [String: String])?["text"] == "quote: \" and slash: \\")
        for invalid in [#"{"source":{"data":"bad\x"}}"#, #"{"source":{"data":"bad\uZZZZ"}}"#, #"{"source":{"data":"unterminated"#] {
            #expect(throws: AgentWorkflowError.self) {
                var record = AgentWorkflowTranscriptRecord()
                try record.append(Data(invalid.utf8)[...])
                _ = try record.finish()
            }
        }
        #expect(throws: AgentWorkflowError.self) {
            var record = AgentWorkflowTranscriptRecord()
            try record.append(Data(#"{"text":""#.utf8)[...])
            try record.append(Data(repeating: 65, count: 2 * 1_024 * 1_024)[...])
        }
    }

    @Test(
        "AgentReplyMonitor reuses the same Antigravity parser across transient SQLite locks and recovers completion after unlock while rejecting non-error gaps",
        arguments: [
            "unlockBeforeStop",
            "unlockAfterStopAtEOF",
            "lockOnlyDuringFinalVerification",
            "lockOnlyDuringFinalVerificationPersistentTimeout",
            "nonErrorGapRejected",
        ]
    )
    func antigravityMonitorRecoversAfterTransientSQLiteLockOnReusedParser(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-monitor-lock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let conversationID = UUID().uuidString.lowercased()
        let logs = root.appendingPathComponent("brain/\(conversationID)/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let transcriptURL = logs.appendingPathComponent("transcript_full.jsonl")
        let nativeDBPath = root.appendingPathComponent("conversations/\(conversationID).db")
        try FileManager.default.createDirectory(at: nativeDBPath.deletingLastPathComponent(), withIntermediateDirectories: true)

        var nativeDB: OpaquePointer?
        try #require(sqlite3_open(nativeDBPath.path, &nativeDB) == SQLITE_OK)
        defer { sqlite3_close(nativeDB) }
        let stepType = scenario == "nonErrorGapRejected" ? 14 : 17
        try #require(sqlite3_exec(nativeDB, "CREATE TABLE steps(idx,step_type,status); INSERT INTO steps VALUES(2,\(stepType),3);", nil, nil, nil) == SQLITE_OK)

        let step0 = #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\nTask\n</USER_REQUEST>"}"# + "\n"
        let step1 = #"{"step_index":1,"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","content":"Interim reply","tool_calls":[]}"# + "\n"
        let step3 = #"{"step_index":3,"type":"SYSTEM_MESSAGE","source":"SYSTEM","status":"DONE","content":"Background done"}"# + "\n"
        let step4 = #"{"step_index":4,"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","content":"Recovered final","tool_calls":[]}"# + "\n"
        try Data((step0 + step1 + step3).utf8).write(to: transcriptURL)

        var locker: OpaquePointer?
        try #require(sqlite3_open(nativeDBPath.path, &locker) == SQLITE_OK)
        var locked = false
        defer {
            if locked {
                _ = sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil)
            }
            sqlite3_close(locker)
        }
        let lockOnlyOnFinal = scenario == "lockOnlyDuringFinalVerification"
            || scenario == "lockOnlyDuringFinalVerificationPersistentTimeout"
        if !lockOnlyOnFinal {
            try #require(sqlite3_exec(locker, "BEGIN EXCLUSIVE;", nil, nil, nil) == SQLITE_OK)
            locked = true
        }

        if scenario == "nonErrorGapRejected" {
            let file = try AgentWorkflowTranscriptFile(
                path: transcriptURL.path,
                parser: AntigravityWorkflowTranscript(nativeTurnID: "step-0", candidate: "")
            )
            // Poll past step 3 while locked (deferred gap).
            let lockedPoll = try await file.poll()
            #expect(lockedPoll.reachedEnd && lockedPoll.outcome == nil)

            // Unlock and append step 4 in place + Stop candidate; non-error step_type=14 MUST still fail closed.
            try #require(sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil) == SQLITE_OK)
            locked = false
            let appendHandle = try FileHandle(forWritingTo: transcriptURL)
            try appendHandle.seekToEnd()
            try appendHandle.write(contentsOf: Data(step4.utf8))
            try appendHandle.close()
            let afterStep4 = try await file.poll()
            #expect(afterStep4.outcome == nil)
            await file.updateCandidate("Recovered final")
            let afterStop = try await file.poll()
            #expect(afterStop.outcome == nil)
            let verified = try await file.verifiedOutcome(at: transcriptURL.path, hasStop: true)
            #expect(verified?.0 == nil)
            return
        }

        let instance = AgentWorkflowInstance(
            hostID: UUID(),
            pluginID: "antigravity",
            processID: 123,
            processRuntimeID: "501:123:1800000000:1",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: conversationID,
            displayName: "AGY Dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let provider = AntigravityPluginCore(sidecar: EchoPluginCore())
        let watchID = UUID()
        let reachedEOF = LockIsolated(false)
        let waitingReason = LockIsolated<String?>(nil)
        let completedOutcome = LockIsolated<(AgentWorkflowTranscriptOutcome, AgentWorkflowTranscriptFile.StopBoundary?)?>(nil)
        let timeout: Duration = scenario == "lockOnlyDuringFinalVerificationPersistentTimeout" ? .milliseconds(500) : .seconds(5)
        let monitor = AgentReplyMonitor(
            state: { _ in .init(isPending: true, instance: instance) },
            completed: { _, _, outcome, _, nativeEnd in
                completedOutcome.setValue((outcome, nativeEnd?.stopBoundary))
            },
            waiting: { _, reason, _ in
                waitingReason.setValue(reason)
            },
            inspect: { $0 },
            verificationTimeout: timeout,
            verifyFinalTranscript: true,
            verificationRecovered: { _, _ in
                reachedEOF.setValue(true)
            },
            onFailure: { Issue.record(Comment(rawValue: $0)) }
        )
        defer { Task { await monitor.shutdown() } }

        let submittedContext = AgentReplyContext(
            id: watchID,
            instance: instance,
            prompt: "Task",
            candidate: .init(kind: .submitted, nativeTurnID: "step-0", transcriptPath: transcriptURL.path, text: "Task", hasPendingWork: false)
        )
        await monitor.verify(submittedContext, provider: provider)

        // Wait until the monitor has consumed step 3 (locked for initial-lock scenarios, unlocked for final-lock scenarios).
        for _ in 0..<80 {
            if reachedEOF.value {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(reachedEOF.value)
        #expect(completedOutcome.value == nil)

        if lockOnlyOnFinal {
            // Primary reader already verified step 2 without a lock; now lock DB so ONLY the reopened final reader hits SQLITE_BUSY.
            try #require(sqlite3_exec(locker, "BEGIN EXCLUSIVE;", nil, nil, nil) == SQLITE_OK)
            locked = true
        }

        // Append step 4 in place (preserving inode, just like Antigravity CLI).
        let writer = try FileHandle(forWritingTo: transcriptURL)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data(step4.utf8))
        try writer.close()

        let stopContext = AgentReplyContext(
            id: watchID,
            instance: instance,
            prompt: "Task",
            candidate: .init(kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcriptURL.path, text: "Recovered final", hasPendingWork: false)
        )

        if scenario == "unlockBeforeStop" {
            try #require(sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil) == SQLITE_OK)
            locked = false
            await monitor.verify(stopContext, provider: provider)
        } else if scenario == "lockOnlyDuringFinalVerificationPersistentTimeout" {
            await monitor.verify(stopContext, provider: provider)
            for _ in 0..<60 {
                if waitingReason.value != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(completedOutcome.value == nil)
            #expect(waitingReason.value != nil)
            await monitor.shutdown()
            return
        } else {
            // Stop arrives while lock is STILL held: either initial reader or reopened final reader hits SQLITE_BUSY.
            await monitor.verify(stopContext, provider: provider)
            try await Task.sleep(for: .milliseconds(400))
            #expect(completedOutcome.value == nil)
            try #require(sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil) == SQLITE_OK)
            locked = false
        }

        for _ in 0..<80 {
            if completedOutcome.value != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let result = try #require(completedOutcome.value)
        #expect(result.0 == .succeeded("Recovered final"))
        let boundary = try #require(result.1)
        #expect(boundary.size == UInt64((step0 + step1 + step3 + step4).utf8.count))
        await monitor.shutdown()
    }
}

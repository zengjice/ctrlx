import CtrlxPluginProtocol
import Foundation
import Testing

struct AgentHandoffJSONLReaderTests {
    @Test
    func resumeVerifiesPrefixAndOnlyDeliversNewRecords() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-resume-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let prefix = "{}\n\n" + String(repeating: "x", count: 200) + "\n"
        try Data(prefix.utf8).write(to: file)
        let first = try AgentHandoffJSONLReader.read(path: file.path, maxLineBytes: 100) { _, _ in }
        try Data((prefix + "{\"new\":true}\n").utf8).write(to: file)
        var lines: [Int] = []
        let next = try AgentHandoffJSONLReader.read(path: file.path, resuming: first, maxLineBytes: 100) { line, data in
            lines.append(line)
            #expect(String(decoding: data, as: UTF8.self) == "{\"new\":true}")
        }
        let full = try AgentHandoffJSONLReader.read(path: file.path, maxLineBytes: 100) { _, _ in }
        #expect(next == full)
        #expect(lines == [4] && next.omittedOversizedLines == 1)
        let unchanged = try AgentHandoffJSONLReader.read(path: file.path, resuming: next, maxLineBytes: 100) { _, _ in
            Issue.record("Unchanged records must not be parsed again")
        }
        #expect(unchanged == next)
    }

    @Test(arguments: ["rewrite", "truncate", "partial", "changed-during-read"])
    func resumeStillRejectsChangedOrIncompleteHistory(change: String) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-resume-change-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("{\"old\":1}\n".utf8).write(to: file)
        let first = try AgentHandoffJSONLReader.read(path: file.path) { _, _ in }
        let contents = switch change {
        case "rewrite": "{\"old\":2}\n{}\n"
        case "truncate": "{}\n"
        case "partial": "{\"old\":1}\n{"
        default: "{\"old\":1}\n{}\n"
        }
        try Data(contents.utf8).write(to: file)
        #expect(throws: (any Error).self) {
            _ = try AgentHandoffJSONLReader.read(path: file.path, resuming: first) { _, _ in
                #expect(change == "changed-during-read")
                try Data((contents + "{}\n").utf8).write(to: file)
            }
        }
    }

    @Test(arguments: [600, 140_000])
    func recoversImageHeavyRowsAndKeepsRawEvidence(imageBytes: Int) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-image-projection-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let row = #"{"payload":{"replacement_history":[{"role":"user","content":[{"type":"input_image","image_url":"data:image/png;base64,"# + String(repeating: "A", count: imageBytes) + #""},{"type":"input_text","text":"保留  two spaces"}]}]},"type":"compacted"}"#
        let bytes = Data((row + "\r\n{}\n").utf8)
        try bytes.write(to: file)
        var recovered: [Int] = []
        var records: [Data] = []
        let result = try AgentHandoffJSONLReader.read(path: file.path, maxLineBytes: 512, recoverOversizedImages: true, onRecoveredLine: { line, rawBytes in
            #expect(line == 1)
            recovered.append(rawBytes)
        }, onOversizedLine: { _, _ in Issue.record("A recoverable image row was omitted") }) { _, data in records.append(data) }
        #expect(result.omittedOversizedLines == 0 && result.totalLines == 2)
        #expect(recovered == [row.utf8.count + 1])
        #expect(records.count == 2 && records[0].count <= 512)
        #expect(String(decoding: records[0], as: UTF8.self).contains("保留  two spaces"))
        #expect(!String(decoding: records[0], as: UTF8.self).contains("data:image"))
        #expect(result.evidence.byteCount == bytes.count)
        #expect(result.evidence.contentSHA256 == AgentHandoffBuilder.sha256Hex(String(decoding: bytes, as: UTF8.self)))
        let ordinary = try AgentHandoffJSONLReader.read(path: file.path, maxLineBytes: 512) { _, _ in }
        #expect(ordinary.omittedOversizedLines == 1)
    }

    @Test(arguments: ["too-much-text", "invalid-escape", "invalid-structure"])
    func unrecoverableProjectionKeepsOversizedPolicy(kind: String) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-image-invalid-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let value = kind == "invalid-escape" ? String(repeating: "A", count: 600) + #"\x"# : String(repeating: "A", count: 600)
        let key = kind == "too-much-text" ? "text" : "image_url"
        let prefix = key == "image_url" ? "data:image/png;base64," : ""
        let broken = kind == "invalid-structure" ? ",," : ","
        let row = "{\"payload\":{\"\(key)\":\"\(prefix)\(value)\"}\(broken)\"type\":\"compacted\"}\n"
        try Data(("{}\n{}\n" + row).utf8).write(to: file)
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AgentHandoffJSONLReader.read(path: file.path, maxLineBytes: 128, recoverOversizedImages: true, onOversizedLine: { line, metadata in
                #expect(line == 3)
                if kind == "too-much-text" {
                    #expect(metadata?["type"] == "compacted")
                }
                throw AgentHandoffExportError("unrecoverable native row")
            }) { line, _ in #expect(line < 3) }
        }
    }

    @Test
    func imageBulkSkippingStillValidatesEscapesAndControlBytes() throws {
        let wrapped = Data(("prefix" + #"{"image_url":"data:image/png;base64,"# + String(repeating: "A", count: 4_096) + #"","id":"kept"}"# + "suffix").utf8)
        var sliced = AgentTranscriptJSONRecord()
        try sliced.append(wrapped[6..<(wrapped.count - 6)])
        let value = try #require(JSONSerialization.jsonObject(with: sliced.finish()) as? [String: String])
        #expect(value["id"] == "kept" && value["image_url"] == "")
        for invalid in [Data([1]), Data([0x80]), Data(#"\x"#.utf8), Data(#"\uZZZZ"#.utf8)] {
            #expect(throws: (any Error).self) {
                var record = AgentTranscriptJSONRecord()
                try record.append(Data(#"{"image_url":"data:image/png;base64,"#.utf8)[...])
                try record.append(Data(repeating: 65, count: 4_096)[...])
                try record.append(invalid[...])
                try record.append(Data(#""}"#.utf8)[...])
                _ = try record.finish()
            }
        }
    }

    @Test(arguments: [false, true])
    func projectionStillRejectsIncompleteOrChangingSources(changes: Bool) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-image-stability-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let row = #"{"image_url":"data:image/png;base64,"# + String(repeating: "A", count: 600) + #""}"#
        try Data((row + (changes ? "\n" : "")).utf8).write(to: file)
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AgentHandoffJSONLReader.read(path: file.path, maxLineBytes: 128, recoverOversizedImages: true) { _, _ in
                if changes {
                    let writer = try FileHandle(forWritingTo: file)
                    defer { try? writer.close() }
                    try writer.seekToEnd()
                    try writer.write(contentsOf: Data("{}\n".utf8))
                } else {
                    Issue.record("An incomplete row was consumed")
                }
            }
        }
    }

    @Test("Retained-state checks run during skipped rows and propagate failures")
    func validatesWhileSkipping() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-skipped-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data((String(repeating: "x", count: 5 * 1_024 * 1_024) + "\n").utf8).write(to: file)
        var consumed = false
        var validations = 0
        do {
            _ = try AgentHandoffJSONLReader.read(path: file.path, maxLineBytes: 16, validateRetainedState: {
                validations += 1
                throw AgentHandoffExportError("retained-state limit")
            }) { _, _ in
                consumed = true
            }
            Issue.record("Expected retained-state failure")
        } catch {
            #expect(error.localizedDescription == "retained-state limit")
        }
        #expect(validations == 1)
        #expect(!consumed)
    }

    @Test("Small transcripts validate retained state at EOF and still reject concurrent writes")
    func validatesAtEOFAndRejectsMutation() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-stability-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("{}\n".utf8).write(to: file)
        var consumed = 0
        var validated = 0
        let result = try AgentHandoffJSONLReader.read(path: file.path, validateRetainedState: {
            validated = consumed
        }) { _, _ in consumed += 1 }
        #expect(validated == 1)
        #expect(result.evidence.contentSHA256 == AgentHandoffBuilder.sha256Hex("{}\n"))

        #expect(throws: AgentHandoffExportError.self) {
            _ = try AgentHandoffJSONLReader.read(path: file.path) { line, _ in
                if line == 1 {
                    let writer = try FileHandle(forWritingTo: file)
                    defer { try? writer.close() }
                    try writer.seekToEnd()
                    try writer.write(contentsOf: Data("{}\n".utf8))
                }
            }
        }
    }

    @Test("Decoded history limits count UTF-8 bytes and structural records independently")
    func decodedHistoryLimits() throws {
        var textBudget = AgentHandoffExportBudget(maximumBytes: 4, maximumRecords: 10)
        try textBudget.add("中")
        try textBudget.add("a")
        #expect(throws: AgentHandoffExportError.self) { try textBudget.add("b") }
        var recordBudget = AgentHandoffExportBudget(maximumBytes: 100, maximumRecords: 2)
        try recordBudget.addRecords(2)
        #expect(throws: AgentHandoffExportError.self) { try recordBudget.addRecords(1) }
    }
}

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

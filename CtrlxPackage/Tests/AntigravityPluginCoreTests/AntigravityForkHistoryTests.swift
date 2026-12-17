import CSQLite
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityForkHistoryTests {
    @Test("A native fork with a suffix-only log exports its verified prefix through the normal handoff path")
    func suffixOnly() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = Branch()
        let child = Branch()
        // Index 339 is inclusive and needs a multi-byte protobuf varint.
        let prefix = [original.user("Task")] + Array(repeating: original.error, count: 290)
            + [original.reply("Video ready")] + Array(repeating: original.error, count: 48)
        try fixture.save(original, steps: prefix + [original.user("Later unrelated work")], log: [0, 291, 340], truncated: [291])
        try fixture.save(child, steps: prefix + [child.user("Slow down"), child.error], log: [340], parent: original, through: 339, truncated: [340])
        let exported = try await fixture.handoff(child)
        #expect(exported.items.map(\.id) == ["step-0", "step-291", "step-340"])
        #expect(exported.items.map(\.text) == ["Task", "Video ready", "Slow down"])
        #expect(exported.items.map(\.sourceConversationID) == [original.id, original.id, child.id])
        #expect(exported.conversationID == child.id)
        #expect(exported.evidence.path == fixture.log(child).resolvingSymlinksInPath().path)
        #expect(exported.evidence.cursor == "line:1")
        #expect(exported.omittedAtSource == 0)
        let built = try AgentHandoffBuilder.build(.init(
            sourcePluginID: exported.pluginID, targetPluginID: "antigravity",
            sourceWorkingDirectory: "/repo", targetWorkingDirectory: "/repo",
            items: exported.items, continuationPrompt: "Continue."
        ))
        #expect(built.selectedItems.count == 3)
        #expect(!built.renderedPrompt.contains("Later unrelated work"))
        #expect(try await fixture.handoff(child, after: "line:1").items.isEmpty)
    }

    @Test("A tool call keeps its native identity across a cut, including when it is still incomplete")
    func splitTool() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let parent = Branch(), child = Branch()
        let prefix = [parent.user("Run"), Step(code: 15, text: "", owner: parent, command: "echo ok")]
        try fixture.save(parent, steps: prefix + [Step(code: 132, text: "Other branch", owner: parent)], log: [0, 1, 2])
        try fixture.save(child, steps: prefix + [Step(code: 132, text: "Correct result", owner: child)], log: [2], parent: parent, through: 1)
        let command = try #require(try await fixture.handoff(child).items.last)
        #expect(command.id == "step-1-tool-0")
        #expect(command.sourceConversationID == parent.id)
        #expect(command.text.contains("Correct result"))
        #expect(!command.text.contains("Other branch"))

        let pending = Branch()
        try fixture.save(pending, steps: prefix, log: [], parent: parent, through: 1)
        let unfinished = try #require(try await fixture.handoff(pending).items.last)
        #expect(unfinished.deduplicationKey == command.deduplicationKey)
        #expect(unfinished.status == "incomplete")
    }

    @Test("A native cut at step zero can omit its protobuf index")
    func firstStepCut() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let parent = Branch(), child = Branch()
        let initial = parent.user("Initial")
        try fixture.save(parent, steps: [initial, parent.reply("Ignored")], log: [0, 1])
        try fixture.save(child, steps: [initial, child.reply("Child reply")], log: [1], parent: parent, through: 0)
        #expect(try await fixture.handoff(child).items.map(\.text) == ["Initial", "Child reply"])
        #expect(try await fixture.handoff(parent).items.map(\.text) == ["Initial", "Ignored"])
    }

    @Test("Chained forks clip both ends of each log and retain the original turn across a boundary")
    func nested() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = Branch(), middle = Branch(), last = Branch()
        let original = [first.user("A"), first.reply("B")]
        let next = original + [middle.user("C")]
        try fixture.save(first, steps: original + [first.user("Outside")], log: [0, 1, 2])
        try fixture.save(middle, steps: next + [middle.reply("Wrong branch")], log: [0, 1, 2, 3], parent: first, through: 1)
        try fixture.save(last, steps: next + [last.reply("D"), last.user("E")], log: [3, 4], parent: middle, through: 2)
        let exported = try await fixture.handoff(last)
        #expect(exported.items.map(\.text) == ["A", "B", "C", "D", "E"])
        #expect(exported.items.map(\.sequence) == [1, 2, 3, 4, 5])
        #expect(exported.items.map(\.nativeTurnID) == ["step-0", "step-0", "step-2", "step-2", "step-4"])
        #expect(try await fixture.handoff(last, after: "line:1").items.map(\.text) == ["E"])

        let verified = try AntigravityContextExporter.verifyIdleAndLocateTranscript(geminiRoot: fixture.root.path, sessionID: last.id)
        #expect(throws: AgentHandoffExportError.self) {
            try AntigravityContextExporter.export(sessionID: last.id, filePath: verified.transcriptPath, verifiedSummary: verified, budget: .init(maximumRecords: 4))
        }
    }

    @Test("Unverifiable inheritance stops before the child suffix can be delivered", arguments: [
        "missingParent", "wrongTrajectory", "changedPayload", "badReference", "wrongKind", "duplicateReference",
        "missingReply", "wrongText", "missingChildInput", "cycle", "escapedLog", "missingReference", "wrongCut", "nonIdle",
        "staleSummary", "malformedOrigin", "wrongParentID", "duplicateStep", "wrongStatus", "lostPrefix",
    ])
    func invalidHistory(problem: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let parent = Branch(), child = Branch()
        let prefix = [parent.user("Task"), parent.reply("Reply")]
        try fixture.save(parent, steps: prefix, log: problem == "missingReply" ? [0] : [0, 1])
        try fixture.save(child, steps: prefix + [child.user("Next")], log: problem == "missingChildInput" ? [] : [2], parent: parent, through: problem == "wrongCut" ? 0 : 1)
        switch problem {
        case "missingParent": try FileManager.default.removeItem(at: fixture.log(parent))
        case "wrongTrajectory": try fixture.sql(parent, "UPDATE trajectory_meta SET trajectory_id='\(UUID())'")
        case "changedPayload": try fixture.sql(child, "UPDATE steps SET step_payload=zeroblob(length(step_payload)) WHERE idx=1")
        case "badReference": try fixture.sql(child, "UPDATE parent_references SET data=x'0a24'")
        case "wrongKind": try fixture.sql(child, "UPDATE parent_references SET data=\(parent.reference(through: 1, kind: 1).blob)")
        case "duplicateReference": try fixture.sql(child, "INSERT INTO parent_references SELECT 1,data FROM parent_references")
        case "wrongText":
            let text = try String(contentsOf: fixture.log(parent), encoding: .utf8)
            try Data(text.replacingOccurrences(of: "Task", with: "Other").utf8).write(to: fixture.log(parent))
        case "cycle": try fixture.sql(parent, "INSERT INTO parent_references VALUES(0,\(child.reference(through: 1).blob))")
        case "escapedLog":
            try FileManager.default.removeItem(at: fixture.log(parent))
            try FileManager.default.createSymbolicLink(at: fixture.log(parent), withDestinationURL: fixture.log(child))
        case "missingReference": try fixture.sql(child, "DELETE FROM parent_references")
        case "lostPrefix": try fixture.sql(child, "DELETE FROM parent_references; DELETE FROM steps WHERE idx<2")
        case "nonIdle": try fixture.sql(nil, "UPDATE conversation_summaries SET not_fully_idle=1 WHERE conversation_id='\(parent.id)'")
        case "staleSummary": try fixture.sql(child, "INSERT INTO steps(idx) VALUES(3)")
        case "malformedOrigin": try fixture.sql(child, "UPDATE steps SET metadata=x'00' WHERE idx=1")
        case "wrongParentID": try fixture.sql(parent, "UPDATE trajectory_meta SET cascade_id='\(UUID())'")
        case "duplicateStep":
            let log = try Data(contentsOf: fixture.log(parent))
            try (log + log).write(to: fixture.log(parent))
        case "wrongStatus": try fixture.sql(child, "UPDATE steps SET status=9 WHERE idx=0")
        default: break
        }
        await #expect(throws: AgentHandoffExportError.self) { try await fixture.handoff(child) }
    }

    @Test("Native user sources distinguish hook injections from implicit child turns")
    func inputSource() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let parent = Branch(), child = Branch()
        let prefix = [
            parent.user("Task"),
            parent.user("Hook", source: 6),
            parent.reply("Answer"),
            parent.user("Child", source: 3),
            parent.reply("Private reply"),
        ]
        try fixture.save(parent, steps: prefix, log: [0, 1, 2, 3, 4])
        try fixture.save(child, steps: prefix, log: [], parent: parent, through: 4)
        #expect(try await fixture.handoff(child).items.map(\.text) == ["Task", "Answer"])
        try fixture.edit(parent, step: 3) { $0["source"] = "SYSTEM_SDK" }
        await #expect(throws: AgentHandoffExportError.self) { try await fixture.handoff(child) }
    }

    @Test("Tool commands and paths must match native arguments after full-log recovery", arguments: [false, true])
    func toolArguments(edit: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let parent = Branch(), child = Branch()
        let tool = edit ? "edit_file" : "run_command"
        let key = edit ? "Path" : "CommandLine"
        let value = edit ? "old.swift" : "echo old"
        let prefix = [
            parent.user("Task"),
            Step(code: 15, text: "", owner: parent, command: value, tool: tool),
            Step(code: 132, text: "Old result", owner: parent),
        ]
        try fixture.save(parent, steps: prefix, log: [0, 1, 2], truncated: [1])
        try fixture.save(child, steps: prefix, log: [], parent: parent, through: 2)
        try fixture.edit(parent, step: 1, full: true) {
            $0["tool_calls"] = [["name": tool, "arguments": "{ \"\(key)\" : \"\(value)\" }"]]
        }
        #expect(try await fixture.handoff(child).items.last?.text.contains(value) == true)
        try fixture.edit(parent, step: 1, full: true) {
            $0["tool_calls"] = [["name": tool, "args": [key: edit ? "NEW.swift" : "echo NEW"]]]
        }
        await #expect(throws: AgentHandoffExportError.self) { try await fixture.handoff(child) }
    }

    @Test("A failed native planner step cannot become a completed response")
    func plannerStatus() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let parent = Branch(), child = Branch()
        let prefix = [parent.user("Task"), Step(code: 15, text: "Failed", owner: parent, status: 7)]
        try fixture.save(parent, steps: prefix, log: [0, 1])
        try fixture.save(child, steps: prefix, log: [], parent: parent, through: 1)
        #expect(try await fixture.handoff(child).items.last?.kind == .error)
        try fixture.edit(parent, step: 1) {
            $0["status"] = "DONE"
            $0["content"] = "Conflicting success"
        }
        await #expect(throws: AgentHandoffExportError.self) { try await fixture.handoff(child) }
    }

    @Test("Native tool failures stay failed across ordinary, recovered and split results", arguments: ["GENERIC", "TOOL_RESPONSE", "COMMAND_OUTPUT"], [false, true])
    func toolResultStatus(type: String, edit: Bool) async throws {
        for route in ["ordinary", "recovered", "split"] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let parent = Branch(), child = Branch()
            let prefix = [parent.user("Task"), Step(
                code: 15,
                text: "",
                owner: parent,
                command: edit ? "file.swift" : "swift test",
                tool: edit ? "edit_file" : "run_command"
            )]
            let result = Step(code: 132, text: "Command exited with code 0.", owner: route == "split" ? child : parent, status: 7)
            if route == "split" {
                try fixture.save(parent, steps: prefix, log: [0, 1])
            } else {
                try fixture.save(parent, steps: prefix + [result], log: [0, 1, 2])
            }
            try fixture.save(
                child,
                steps: prefix + [result],
                log: route == "split" ? [2] : [],
                parent: parent,
                through: route == "split" ? 1 : 2
            )
            let owner = route == "split" ? child : parent
            for full in [false, true] {
                try fixture.edit(owner, step: 2, full: full) {
                    $0["type"] = type
                    if route == "recovered", !full {
                        $0["truncated_fields"] = [edit ? "error" : "content"]
                        $0[edit ? "error" : "content"] = "short"
                    }
                }
            }
            let failed = try #require(try await fixture.handoff(child).items.last)
            #expect(failed.status == "failed")
            #expect(failed.sourceConversationID == parent.id)
            try fixture.edit(owner, step: 2, full: route == "recovered") { $0["status"] = "DONE" }
            await #expect(throws: AgentHandoffExportError.self) { try await fixture.handoff(child) }
        }
    }

    @Test("A completed native command step preserves a failing process exit code")
    func completedToolWithFailedCommand() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let parent = Branch(), child = Branch()
        let steps = [
            parent.user("Task"),
            Step(code: 15, text: "", owner: parent, command: "swift test"),
            Step(code: 132, text: "Command exited with code 1.", owner: parent),
        ]
        try fixture.save(parent, steps: steps, log: [0, 1, 2])
        try fixture.save(child, steps: steps, log: [], parent: parent, through: 2)
        let command = try #require(try await fixture.handoff(child).items.last)
        #expect(command.exitCode == 1)
        #expect(command.status == "failed")
    }

    @Test("An unresolved native tool result cannot be exported as completed")
    func unresolvedToolResult() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let parent = Branch(), child = Branch()
        let steps = [
            parent.user("Task"),
            Step(code: 15, text: "", owner: parent, command: "file.swift", tool: "edit_file"),
            Step(code: 132, text: "Pending", owner: parent, status: 9),
        ]
        try fixture.save(parent, steps: steps, log: [0, 1, 2])
        try fixture.save(child, steps: steps, log: [], parent: parent, through: 2)
        try fixture.edit(parent, step: 2) { $0["status"] = "RUNNING" }
        await #expect(throws: AgentHandoffExportError.self) { try await fixture.handoff(child) }
    }

    @Test("An unrelated recovery pass never requires a hidden subagent response")
    func truncatedImplicitTurn() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let parent = Branch(), child = Branch()
        let prefix = [parent.user("Task"), parent.user("Child", source: 3), parent.reply("Private reply")]
        try fixture.save(parent, steps: prefix, log: [0, 1, 2], truncated: [2])
        try fixture.save(child, steps: prefix + [child.user("Next request")], log: [3], parent: parent, through: 2, truncated: [3])
        let result = try await fixture.handoff(child)
        #expect(result.items.map(\.text) == ["Task", "Next request"])
        #expect(result.omittedAtSource == 0)
    }

    @Test("An oversized row only blocks a fork when a required step is missing", arguments: [false, true])
    func oversizedRow(inherited: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let parent = Branch(), child = Branch()
        let steps = [parent.user("Task"), parent.reply("Answer")]
        try fixture.save(parent, steps: steps, log: [0, 1])
        try fixture.save(child, steps: Array(steps.prefix(inherited ? 2 : 1)), log: [], parent: parent, through: inherited ? 1 : 0)
        try fixture.edit(parent, step: 1) { $0["thinking"] = String(repeating: "x", count: AgentHandoffJSONLReader.defaultMaxLineBytes) }
        if inherited {
            await #expect(throws: AgentHandoffExportError.self) { try await fixture.handoff(child) }
        } else {
            let exported = try await fixture.handoff(child)
            #expect(exported.items.map(\.text) == ["Task"])
            #expect(exported.omittedAtSource == 0)
        }
    }

    @Test("A verified native fork with no suffix can receive a delta")
    func inheritedDelta() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let parent = Branch(), child = Branch()
        let steps = [parent.user("Task"), parent.reply("Answer")]
        try fixture.save(parent, steps: steps, log: [0, 1])
        try fixture.save(child, steps: steps, log: [], parent: parent, through: 1)
        let original = try await fixture.handoff(child)
        let current = try await fixture.handoff(child)
        #expect(current.inheritedConversationIDs == [parent.id])
        let update = AgentHandoffItem(id: "new", sequence: 3, kind: .assistantMessage, role: .assistant, text: "Update", sourcePluginID: "codex", sourceConversationID: "B")
        let delta = try AgentHandoffDelta.select(
            items: original.items + [update],
            baseline: original.items,
            targetItems: current.items,
            targetPluginID: current.pluginID,
            targetConversationID: child.id,
            inheritedConversationIDs: current.inheritedConversationIDs,
            baselineFrontier: original.nativeFrontier
        )
        #expect(delta.items == [update])
    }

    @Test("A nested fork rewind cannot reuse an older ancestor as its handoff frontier")
    func inheritedRewind() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let a = Branch(), b = Branch(), c = Branch()
        let first = a.user("A")
        let steps = [first, b.user("B")]
        try fixture.save(a, steps: [first], log: [0])
        try fixture.save(b, steps: steps, log: [1], parent: a, through: 0)
        try fixture.save(c, steps: steps, log: [], parent: b, through: 1)
        let original = try await fixture.handoff(c)
        #expect(original.nativeFrontier == original.items.last)
        try fixture.sql(c, "DELETE FROM steps WHERE idx=1; UPDATE parent_references SET data=\(a.reference(through: 0).blob)")
        try fixture.sql(nil, "UPDATE conversation_summaries SET step_count=1 WHERE conversation_id='\(c.id)'")
        let current = try await fixture.handoff(c)
        #expect(current.inheritedConversationIDs == [a.id])
        #expect(current.items.map(\.text) == ["A"])
        #expect(current.evidence.contentSHA256 == original.evidence.contentSHA256)
        #expect(throws: AgentHandoffExportError.self) {
            try AgentHandoffDelta.select(
                items: original.items, baseline: original.items, targetItems: current.items,
                targetPluginID: current.pluginID, targetConversationID: c.id,
                inheritedConversationIDs: current.inheritedConversationIDs,
                baselineFrontier: original.nativeFrontier
            )
        }
    }

    @Test("Rewinding a cross-Fork edit result cannot keep its completed handoff frontier")
    func editResultRewind() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let parent = Branch(), child = Branch()
        let prefix = [parent.user("Task"), Step(code: 15, text: "", owner: parent, command: "file.swift", tool: "edit_file")]
        try fixture.save(parent, steps: prefix, log: [0, 1])
        try fixture.save(child, steps: prefix + [Step(code: 132, text: "Edited", owner: child)], log: [2], parent: parent, through: 1)
        let original = try await fixture.handoff(child)
        let completed = try #require(original.nativeFrontier)
        #expect(completed.status == "completed")
        try fixture.sql(child, "DELETE FROM steps WHERE idx=2")
        try fixture.sql(nil, "UPDATE conversation_summaries SET step_count=2 WHERE conversation_id='\(child.id)'")
        try Data().write(to: fixture.log(child))
        let current = try await fixture.handoff(child)
        let incomplete = try #require(current.nativeFrontier)
        #expect(incomplete.deduplicationKey == completed.deduplicationKey)
        #expect(incomplete.text == completed.text)
        #expect(incomplete.status == "incomplete")
        #expect(throws: AgentHandoffExportError.self) {
            try AgentHandoffDelta.select(
                items: original.items, baseline: original.items, targetItems: current.items,
                targetPluginID: current.pluginID, targetConversationID: child.id,
                inheritedConversationIDs: current.inheritedConversationIDs, baselineFrontier: completed
            )
        }
        let update = AgentHandoffItem(
            id: "update",
            sequence: 3,
            kind: .assistantMessage,
            role: .assistant,
            text: "New work",
            sourcePluginID: "codex",
            sourceConversationID: "B"
        )
        let delta = try AgentHandoffDelta.select(
            items: current.items + [update], baseline: current.items, targetItems: await fixture.handoff(child).items,
            targetPluginID: current.pluginID, targetConversationID: child.id,
            inheritedConversationIDs: current.inheritedConversationIDs, baselineFrontier: incomplete
        )
        #expect(delta.items == [update])
    }

    private struct Step {
        let code: Int
        let text: String
        let owner: Branch
        var command: String?
        var tool = "run_command"
        var source: UInt8 = 4
        var status: UInt8 = 3

        var arguments: [String: String] {
            [tool == "run_command" ? "CommandLine" : "Path": command]
                .compactMapValues { $0 }
        }

        func record(_ index: Int, truncated: Bool) -> [String: Any] {
            var record: [String: Any] = [
                "type": code == 14 ? "USER_INPUT" : "PLANNER_RESPONSE",
                "step_index": index, "status": status == 7 ? "ERROR" : "DONE",
                "source": code == 14 ? [3: "USER_IMPLICIT", 4: "USER_EXPLICIT", 6: "SYSTEM_SDK"][source] ?? "UNKNOWN" : "MODEL",
                "content": truncated ? "short" : text,
            ]
            if truncated {
                record["truncated_fields"] = [command == nil ? "content" : "tool_calls"]
            }
            if command != nil {
                record["tool_calls"] = [["name": tool, "args": arguments]]
            }
            if code == 132 {
                record["type"] = "GENERIC"
            }
            return record
        }
    }

    private struct Branch {
        let id = UUID().uuidString.lowercased()
        let trajectory = UUID().uuidString.lowercased()
        func user(_ text: String, source: UInt8 = 4) -> Step {
            Step(code: 14, text: text, owner: self, source: source)
        }

        func reply(_ text: String) -> Step {
            Step(code: 15, text: text, owner: self)
        }

        var error: Step {
            Step(code: 17, text: "", owner: self)
        }

        func reference(through index: Int, kind: UInt8 = 2) -> Data {
            let cut = index == 0 ? Data() : Data([16]) + varint(index)
            return Data([10, 36]) + Data(trajectory.utf8) + cut
                + Data([24, 4, 32, 17, 40, kind, 50, 36]) + Data(id.utf8)
        }

        func metadata(_ index: Int, source: UInt8) -> Data {
            var origin = Data([10, 36]) + Data(trajectory.utf8)
            if index != 0 {
                origin += Data([16]) + varint(index)
            }
            origin += Data([34, 36]) + Data(id.utf8)
            return Data([24, source, 162, 1]) + varint(origin.count) + origin
        }

        func varint(_ value: Int) -> Data {
            if value < 128 {
                return Data([UInt8(value)])
            }
            return Data([UInt8(value & 127) | 128]) + varint(value >> 7)
        }
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-fork-\(UUID())")
        var base: URL {
            root.appendingPathComponent("antigravity-cli")
        }

        init() throws {
            try FileManager.default.createDirectory(at: base.appendingPathComponent("conversations"), withIntermediateDirectories: true)
            try sql(nil, "CREATE TABLE conversation_summaries(conversation_id TEXT PRIMARY KEY, status TEXT, not_fully_idle INTEGER, step_count INTEGER, last_modified_time TEXT)")
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }

        func log(_ branch: Branch) -> URL {
            base.appendingPathComponent("brain/\(branch.id)/.system_generated/logs/transcript.jsonl")
        }

        func edit(_ branch: Branch, step: Int, full: Bool = false, change: (inout [String: Any]) -> Void) throws {
            let url = full ? log(branch).deletingLastPathComponent().appendingPathComponent("transcript_full.jsonl") : log(branch)
            var data = Data()
            for line in try Data(contentsOf: url).split(separator: 10) {
                var row = try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
                if row["step_index"] as? Int == step {
                    change(&row)
                }
                data += try JSONSerialization.data(withJSONObject: row)
                data.append(10)
            }
            try data.write(to: url)
        }

        func sql(_ branch: Branch?, _ query: String) throws {
            let path = base.appendingPathComponent(branch.map { "conversations/\($0.id).db" } ?? "conversation_summaries.db")
            var handle: OpaquePointer?
            defer { sqlite3_close(handle) }
            guard sqlite3_open(path.path, &handle) == SQLITE_OK, sqlite3_exec(handle, query, nil, nil, nil) == SQLITE_OK else {
                throw AgentHandoffExportError("Fixture database error.")
            }
        }

        func save(_ branch: Branch, steps: [Step], log indices: [Int], parent: Branch? = nil, through: Int = 0, truncated: Set<Int> = []) throws {
            try sql(nil, "INSERT INTO conversation_summaries VALUES('\(branch.id)', 'CASCADE_RUN_STATUS_IDLE', 0, \(steps.count), 'stamp')")
            var statements = [
                "CREATE TABLE trajectory_meta(trajectory_id TEXT, cascade_id TEXT, trajectory_type INTEGER, source INTEGER)",
                "INSERT INTO trajectory_meta VALUES('\(branch.trajectory)', '\(branch.id)', 4, 17)",
                "CREATE TABLE parent_references(idx INTEGER PRIMARY KEY, data BLOB)",
                "CREATE TABLE steps(idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, step_format INTEGER, metadata BLOB, step_payload BLOB)",
            ]
            if let parent {
                statements.append("INSERT INTO parent_references VALUES(0, \(parent.reference(through: through).blob))")
            }
            for (index, step) in steps.enumerated() {
                let meta = step.owner.metadata(index, source: step.code == 14 ? step.source : 2)
                var payload = Data([8]) + branch.varint(step.code) + Data([32, step.status, 42, UInt8(meta.count)]) + meta
                let length = UInt8(step.text.utf8.count)
                if step.command != nil {
                    let args = try JSONSerialization.data(withJSONObject: step.arguments)
                    let tool = Data([18, UInt8(step.tool.utf8.count)]) + Data(step.tool.utf8) + Data([26, UInt8(args.count)]) + args
                    payload += Data([162, 1, UInt8(tool.count) + 2, 58, UInt8(tool.count)]) + tool
                } else {
                    payload += Data([step.code == 14 ? 154 : 162, 1, length + 2, step.code == 14 ? 18 : 10, length]) + Data(step.text.utf8)
                }
                statements.append("INSERT INTO steps VALUES(\(index), \(step.code), \(step.status), 0, \(meta.blob), \(payload.blob))")
            }
            try sql(branch, "BEGIN;" + statements.joined(separator: ";") + ";COMMIT")
            let file = log(branch)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            for full in [false, true] {
                var data = Data()
                for i in indices {
                    data += try JSONSerialization.data(withJSONObject: steps[i].record(i, truncated: !full && truncated.contains(i)))
                    data.append(10)
                }
                try data.write(to: full ? file.deletingLastPathComponent().appendingPathComponent("transcript_full.jsonl") : file)
            }
        }

        func handoff(_ branch: Branch, after: String? = nil) async throws -> AgentHandoffExport {
            let core = AntigravityPluginCore(sidecar: EchoPluginCore())
            let invocation = AgentResumeInvocation(executable: "/bin/agy", arguments: [], configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": root.path])
            return try await withDependencies {
                $0[AntigravityTranscriptClient.self] = .liveValue
            } operation: {
                try await core.exportHandoffHistory(sessionID: branch.id, projectPath: "/repo", invocation: invocation, afterCursor: after)
            }
        }
    }
}

private extension Data {
    var blob: String {
        "x'" + map { String(format: "%02x", $0) }.joined() + "'"
    }
}

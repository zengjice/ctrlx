import ArgumentParser
import Foundation
import Testing
@testable import CtrlxCLI

struct ContextCommandTests {
    @Test("context read parses valid handoff, item, range and budget flags")
    func parsesValidOptions() throws {
        let id = UUID()
        let listed = try #require(CtrlxCLI.parseAsRoot([
            "context", "read",
            "--handoff", id.uuidString,
            "--after", "5",
            "--limit", "10",
            "--max-chars", "4000",
            "--json",
        ]) as? ContextReadCommand)
        #expect(try listed.parameters() == [
            "handoffId": .string(id.uuidString.lowercased()),
            "afterSequence": .int(5),
            "limit": .int(10),
            "maxChars": .int(4_000),
        ])

        let single = try ContextReadCommand.parse([
            "--handoff", id.uuidString,
            "--item", "step-4",
            "--offset", "2000",
            "--max-chars", "4000",
        ])
        #expect(try single.parameters() == [
            "handoffId": .string(id.uuidString.lowercased()),
            "itemId": .string("step-4"),
            "offset": .int(2_000),
            "maxChars": .int(4_000),
        ])
    }

    @Test("context read rejects target override flags", arguments: ["--pane", "--room", "--session", "--window"])
    func rejectsTargetOverrides(_ flag: String) throws {
        let command = try ContextReadCommand.parse(["--handoff", UUID().uuidString, flag, "other"])
        #expect(throws: (any Error).self) { try command.parameters() }
    }

    @Test("context read rejects invalid UUID, bounds, and conflicting flags")
    func rejectsInvalidParameters() throws {
        let validID = UUID().uuidString

        let badID = try ContextReadCommand.parse(["--handoff", "not-a-uuid"])
        #expect(throws: (any Error).self) { try badID.parameters() }

        let conflictAfter = try ContextReadCommand.parse(["--handoff", validID, "--item", "i-1", "--after", "1"])
        #expect(throws: (any Error).self) { try conflictAfter.parameters() }

        let conflictLimit = try ContextReadCommand.parse(["--handoff", validID, "--item", "i-1", "--limit", "5"])
        #expect(throws: (any Error).self) { try conflictLimit.parameters() }

        let badLimit = try ContextReadCommand.parse(["--handoff", validID, "--limit", "51"])
        #expect(throws: (any Error).self) { try badLimit.parameters() }

        let smallChars = try ContextReadCommand.parse(["--handoff", validID, "--max-chars", "100"])
        #expect(throws: (any Error).self) { try smallChars.parameters() }

        let negativeOffset = try ContextReadCommand.parse(["--handoff", validID, "--offset=-1"])
        #expect(throws: (any Error).self) { try negativeOffset.parameters() }

        #expect(throws: (any Error).self) {
            _ = try ContextReadCommand.parse(["--handoff", validID, "--offset", "-1"])
        }
    }
}

import ArgumentParser
import Foundation
import Testing
@testable import CtrlxCLI

struct WorkflowCommandTests {
    @Test
    func explicitCompletionUsesOnlyInvocationAndRejectsOverrides() throws {
        let id = UUID().uuidString
        let command = try #require(CtrlxCLI.parseAsRoot(["workflow", "complete-step", "--invocation", id]) as? WorkflowCompleteStepCommand)
        #expect(try command.parameters() == ["invocationId": .string(id)])
        for flag in ["--pane", "--session", "--window"] {
            let invalid = try WorkflowCompleteStepCommand.parse(["--invocation", id, flag, "other"])
            #expect(throws: (any Error).self) { try invalid.parameters() }
        }
    }

    @Test
    func shareIsNotAWorkflowCommand() {
        #expect(throws: (any Error).self) {
            try CtrlxCLI.parseAsRoot(["workflow", "share", "--invocation", UUID().uuidString, "--file", "report.md"])
        }
    }

    @Test
    func attachmentsCarryOnlyTheCurrentInvocation() throws {
        let id = UUID()
        let command = try WorkflowAttachmentsCommand.parse(["--invocation", id.uuidString, "--json"])
        #expect(try command.parameters() == ["invocationId": .string(id.uuidString)])
        #expect(try CtrlxCLI.parseAsRoot(["workflow", "attachments", "--invocation", id.uuidString]) is WorkflowAttachmentsCommand)
        for flag in ["--pane", "--session", "--window"] {
            let overridden = try WorkflowAttachmentsCommand.parse(["--invocation", id.uuidString, flag, "other"])
            #expect(throws: (any Error).self) { try overridden.parameters() }
        }
        let invalid = try WorkflowAttachmentsCommand.parse(["--invocation", "not-an-id"])
        #expect(throws: (any Error).self) { try invalid.parameters() }
    }

    @Test
    func finishCarriesExactInvocationAndLiteralReason() throws {
        let invocation = UUID()
        let reason = "审查通过\n$skill / literal; text"
        let command = try WorkflowFinishCommand.parse(["--invocation", invocation.uuidString, "--reason", reason])
        #expect(try command.parameters() == ["invocationId": .string(invocation.uuidString), "reason": .string(reason)])
        #expect(try CtrlxCLI.parseAsRoot(["workflow", "finish", "--invocation", invocation.uuidString, "--reason", reason]) is WorkflowFinishCommand)
    }

    @Test
    func exitLoopUsesTheCurrentInvocationAndReason() throws {
        let id = UUID()
        let arguments = ["--invocation", id.uuidString, "--reason", "Review passed"]
        let command = try #require(try CtrlxCLI.parseAsRoot(["workflow", "exit-loop"] + arguments) as? WorkflowExitLoopCommand)
        #expect(try command.request.parameters() == ["invocationId": .string(id.uuidString), "reason": .string("Review passed")])
        let override = try WorkflowExitLoopCommand.parse(arguments + ["--pane", "%1"])
        #expect(throws: (any Error).self) { try override.request.parameters() }
    }

    @Test(arguments: ["--pane", "--session", "--window"])
    func finishCannotTargetAnotherAgent(_ flag: String) throws {
        let command = try WorkflowFinishCommand.parse(["--invocation", UUID().uuidString, "--reason", "Done", flag, "other"])
        #expect(throws: (any Error).self) { try command.parameters() }
    }

    @Test(arguments: ["", "not-a-uuid", "%1"])
    func invalidInvocationIsRejectedBeforeConnecting(_ id: String) throws {
        let command = try WorkflowFinishCommand.parse(["--invocation", id, "--reason", "Done"])
        #expect(throws: (any Error).self) { try command.parameters() }
    }

    @Test(arguments: ["", " \n", String(repeating: "猫", count: 2_731)])
    func reasonUsesUTF8ByteLimit(_ reason: String) throws {
        let command = try WorkflowFinishCommand.parse(["--invocation", UUID().uuidString, "--reason", reason])
        #expect(throws: (any Error).self) { try command.parameters() }
    }

    @Test
    func launchCatalogAndStartLaunchSpecsParseCorrectly() throws {
        let catalog = try #require(
            CtrlxCLI.parseAsRoot(["workflow", "launch-catalog", "--plugin-id", "codex", "--provider-id", "openai", "--refresh"]) as? WorkflowLaunchCatalogCommand
        )
        #expect(try catalog.parameters() == [
            "plugin_id": .string("codex"),
            "provider_id": .string("openai"),
            "refresh": .bool(true),
        ])
        let invalidCatalog = try WorkflowLaunchCatalogCommand.parse(["--provider-id", "openai"])
        #expect(throws: ValidationError.self) { try invalidCatalog.parameters() }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let roleID = UUID()
        let specsFile = dir.appendingPathComponent("launch-specs.json")
        try Data(#"{"\#(roleID.uuidString)":{"pluginID":"codex","destination":"followBoundRole"}}"#.utf8).write(to: specsFile)
        let start = try WorkflowStartCommand.parse([
            UUID().uuidString, "--revision", "1", "--expires-at", "2026-12-31T00:00:00Z", "--launch-specs", specsFile.path,
        ])
        let params = try start.parameters()
        #expect(params["role_launch_specs"] == .object([
            roleID.uuidString: .object(["pluginID": .string("codex"), "destination": .string("followBoundRole")]),
        ]))
    }
}

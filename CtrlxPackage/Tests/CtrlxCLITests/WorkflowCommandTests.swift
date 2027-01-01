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

    @Test
    func returnToLoopUsesTheCurrentInvocationAndReasonAndRejectsOverrides() throws {
        let id = UUID()
        let arguments = ["--invocation", id.uuidString, "--reason", "TC2 failed on empty state"]
        let command = try #require(try CtrlxCLI.parseAsRoot(["workflow", "return-to-loop"] + arguments) as? WorkflowReturnToLoopCommand)
        #expect(try command.parameters() == ["invocationId": .string(id.uuidString), "reason": .string("TC2 failed on empty state")])
        for flag in ["--pane", "--session", "--window"] {
            let override = try WorkflowReturnToLoopCommand.parse(arguments + [flag, "%1"])
            #expect(throws: (any Error).self) { try override.parameters() }
        }
        let remote = try WorkflowReturnToLoopCommand.parse(arguments + ["--host", "remote-mac"])
        #expect(throws: (any Error).self) { try remote.parameters() }
        let blank = try WorkflowReturnToLoopCommand.parse(["--invocation", id.uuidString, "--reason", "   "])
        #expect(throws: (any Error).self) { try blank.parameters() }
    }

    @Test
    func acceptanceOptionParsesForWorkflowAndOrbieShowAndStartAndRejectsPublishConflict() throws {
        let id = UUID()
        let roomID = UUID()
        let show = try #require(
            CtrlxCLI.parseAsRoot(["workflow", "show", id.uuidString, "--acceptance", "--commit"]) as? WorkflowShowCommand
        )
        #expect(try show.parameters() == [
            "id": .string(id.uuidString),
            "commit": .bool(true),
            "acceptance": .bool(true),
        ])
        let showConflict = try WorkflowShowCommand.parse([id.uuidString, "--acceptance", "--publish"])
        #expect(throws: ValidationError.self) { try showConflict.parameters() }

        let start = try WorkflowStartCommand.parse([
            id.uuidString, "--revision", "9", "--expires-at", "2026-12-31T00:00:00Z",
            "--room-id", roomID.uuidString, "--acceptance", "--commit",
        ])
        let startParams = try start.parameters()
        #expect(startParams["acceptance"] == .bool(true))
        #expect(startParams["commit"] == .bool(true))
        let startConflict = try WorkflowStartCommand.parse([
            id.uuidString, "--revision", "9", "--expires-at", "2026-12-31T00:00:00Z",
            "--room-id", roomID.uuidString, "--acceptance", "--publish",
        ])
        #expect(throws: ValidationError.self) { try startConflict.parameters() }

        let orbieShow = try #require(
            CtrlxCLI.parseAsRoot(["orbie", "workflows", "show", id.uuidString, "--acceptance"]) as? OrbieWorkflowsShowCommand
        )
        #expect(try orbieShow.parameters() == [
            "id": .string(id.uuidString),
            "acceptance": .bool(true),
        ])
        let orbieStart = try OrbieWorkflowsStartCommand.parse([
            id.uuidString, "--revision", "9", "--request-id", UUID().uuidString,
            "--expires-at", "2026-12-31T00:00:00Z", "--room-id", roomID.uuidString, "--acceptance",
        ])
        #expect(try orbieStart.parameters()["acceptance"] == .bool(true))
        let orbieConflict = try OrbieWorkflowsStartCommand.parse([
            id.uuidString, "--revision", "9", "--request-id", UUID().uuidString,
            "--expires-at", "2026-12-31T00:00:00Z", "--room-id", roomID.uuidString, "--acceptance", "--publish",
        ])
        #expect(throws: ValidationError.self) { try orbieConflict.parameters() }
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
        let roomID = UUID()
        let start = try WorkflowStartCommand.parse([
            UUID().uuidString, "--revision", "1", "--expires-at", "2026-12-31T00:00:00Z", "--launch-specs", specsFile.path,
            "--room-id", roomID.uuidString,
        ])
        let params = try start.parameters()
        #expect(params["role_launch_specs"] == .object([
            roleID.uuidString: .object(["pluginID": .string("codex"), "destination": .string("followBoundRole")]),
        ]))
        #expect(params["room_id"] == .string(roomID.uuidString))
        #expect(params["allow_directory_mismatch"] == nil)
        #expect(throws: (any Error).self) {
            try WorkflowStartCommand.parse([
                UUID().uuidString, "--revision", "1", "--expires-at", "2026-12-31T00:00:00Z", "--allow-directory-mismatch",
            ])
        }

        let runsWithRoom = try WorkflowRunsCommand.parse(["--room-id", roomID.uuidString])
        #expect(try runsWithRoom.parameters()["room_id"] == .string(roomID.uuidString))

        let defFile = dir.appendingPathComponent("def.json")
        try Data(#"{"id":"\#(UUID().uuidString)"}"#.utf8).write(to: defFile)
        let save = try WorkflowSaveCommand.parse(["--file", defFile.path, "--revision", "2", "--clear-working-directory"])
        let saveParams = try save.parameters()
        #expect(saveParams["revision"] == .int(2))
        #expect(saveParams["clear_working_directory"] == .bool(true))

        let orbieStart = try OrbieWorkflowsStartCommand.parse([
            UUID().uuidString, "--revision", "1", "--request-id", UUID().uuidString,
            "--expires-at", "2026-12-31T00:00:00Z", "--room-id", roomID.uuidString,
        ])
        #expect(try orbieStart.parameters()["roomID"] == .string(roomID.uuidString))
        #expect(try orbieStart.parameters()["allowDirectoryMismatch"] == nil)
        #expect(throws: (any Error).self) {
            try OrbieWorkflowsStartCommand.parse([
                UUID().uuidString, "--revision", "1", "--request-id", UUID().uuidString,
                "--expires-at", "2026-12-31T00:00:00Z", "--allow-directory-mismatch",
            ])
        }

        let orbieSave = try OrbieWorkflowsSaveCommand.parse(["--file", defFile.path, "--revision", "2", "--clear-working-directory"])
        let orbieSaveParams = try orbieSave.parameters()
        #expect(orbieSaveParams["clearWorkingDirectory"] == .bool(true))
    }

    @Test
    func removedWorkflowTemplateSubcommandsFailAndStartParsesPresetOptionsAndRoomID() throws {
        #expect(throws: (any Error).self) { try CtrlxCLI.parseAsRoot(["workflow", "templates"]) }
        #expect(throws: (any Error).self) { try CtrlxCLI.parseAsRoot(["workflow", "template", "feature"]) }

        let defID = UUID(), roomID = UUID()
        let base = [defID.uuidString, "--revision", "8", "--expires-at", "2026-12-31T00:00:00Z"]
        let commitCmd = try WorkflowStartCommand.parse(base + ["--commit", "--room-id", roomID.uuidString])
        let commitParams = try commitCmd.parameters()
        #expect(commitParams["commit"] == .bool(true))
        #expect(commitParams["room_id"] == .string(roomID.uuidString))

        let publishCmd = try WorkflowStartCommand.parse(base + ["--room-id", roomID.uuidString, "--publish", "--no-artifacts"])
        let publishParams = try publishCmd.parameters()
        #expect(publishParams["publish"] == .bool(true))
        #expect(publishParams["requires_artifacts"] == .bool(false))

        // Round 2 #3: Omitting --room-id without an explicit --request-id (new start) fails validation,
        // while supplying --request-id without --room-id still parses for legacy idempotent replay.
        let missingRoomNewStart = try WorkflowStartCommand.parse(base)
        #expect(throws: ValidationError.self) { try missingRoomNewStart.parameters() }
        let legacyReplayID = UUID()
        let legacyReplayCmd = try WorkflowStartCommand.parse(base + ["--request-id", legacyReplayID.uuidString])
        let legacyReplayParams = try legacyReplayCmd.parameters()
        #expect(legacyReplayParams["request_id"] == .string(legacyReplayID.uuidString))
        #expect(legacyReplayParams["room_id"] == nil)

        let invalidNoArtifacts = try WorkflowStartCommand.parse(base + ["--no-artifacts"])
        #expect(throws: ValidationError.self) { try invalidNoArtifacts.parameters() }
        let invalidCombo = try WorkflowStartCommand.parse(base + ["--commit", "--publish"])
        #expect(throws: ValidationError.self) { try invalidCombo.parameters() }
    }

    @Test("accept-background omits new confirmation keys for legacy calls and forwards audited flags when supplied")
    func acceptBackgroundConfirmationFlagsParseCorrectly() throws {
        let runID = UUID()
        let callID = UUID()
        let legacy = try WorkflowAcceptBackgroundCommand.parse([
            runID.uuidString, callID.uuidString, "--revision", "3", "--sha256", "abc123",
        ])
        let legacyParams = try legacy.parameters()
        #expect(legacyParams["run_id"] == .string(runID.uuidString))
        #expect(legacyParams["invocation_id"] == .string(callID.uuidString))
        #expect(legacyParams["revision"] == .int(3))
        #expect(legacyParams["sha256"] == .string("abc123"))
        #expect(legacyParams["expected_turn_id"] == nil)
        #expect(legacyParams["confirmed_live_process"] == nil)
        #expect(legacyParams["confirmed_later_conversation"] == nil)
        #expect(legacyParams["confirmed_unrequested_completion"] == nil)

        let elevated = try WorkflowAcceptBackgroundCommand.parse([
            runID.uuidString, "--invocation", callID.uuidString,
            "--revision", "4", "--sha256", "def456",
            "--turn-id", "turn-1",
            "--confirm-live-process",
            "--confirm-later-conversation",
            "--confirm-unrequested-completion",
        ])
        let elevatedParams = try elevated.parameters()
        #expect(elevatedParams["expected_turn_id"] == .string("turn-1"))
        #expect(elevatedParams["confirmed_live_process"] == .bool(true))
        #expect(elevatedParams["confirmed_later_conversation"] == .bool(true))
        #expect(elevatedParams["confirmed_unrequested_completion"] == .bool(true))

        let emptyTurn = try WorkflowAcceptBackgroundCommand.parse([
            runID.uuidString, callID.uuidString, "--revision", "4", "--sha256", "def456", "--turn-id", "",
        ])
        #expect(throws: (any Error).self) {
            _ = try emptyTurn.parameters()
        }
    }

    @Test
    func workflowStartParsesAndValidatesMaxRoundsBounds() throws {
        let defID = UUID().uuidString
        let roomID = UUID().uuidString
        let expiresAt = "2030-01-01T00:00:00Z"
        let maxAllowed = Int(Int32.max)

        for rounds in [1, 5, maxAllowed] {
            let cmd = try WorkflowStartCommand.parse([
                defID, "--revision", "8", "--expires-at", expiresAt, "--room-id", roomID, "--max-rounds", "\(rounds)",
            ])
            let params = try cmd.parameters()
            #expect(params["max_rounds"] == .int(rounds))
        }

        let omitted = try WorkflowStartCommand.parse([
            defID, "--revision", "8", "--expires-at", expiresAt, "--room-id", roomID,
        ])
        #expect(try omitted.parameters()["max_rounds"] == nil)

        for invalid in ["0", "-1", "\(maxAllowed + 1)"] {
            let cmd = try WorkflowStartCommand.parse([
                defID, "--revision", "8", "--expires-at", expiresAt, "--room-id", roomID, "--max-rounds=\(invalid)",
            ])
            #expect(throws: ValidationError.self) {
                _ = try cmd.parameters()
            }
        }
    }
}

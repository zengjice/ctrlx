import ArgumentParser
import Foundation
import Testing
@testable import CtrlxCLI

struct ScheduleCommandTests {
    @Test
    func tc25ScheduleAndTimerAliasParseFullCommandMatrix() throws {
        let id = UUID().uuidString
        let defID = UUID().uuidString
        let roomID = UUID().uuidString
        let agentID = "\(UUID().uuidString)/\(UUID().uuidString)"

        for root in ["schedule", "timer"] {
            #expect(try CtrlxCLI.parseAsRoot([root, "list", "--json"]) is ScheduleListCommand)

            let show = try #require(try CtrlxCLI.parseAsRoot([root, "show", id, "--json"]) as? ScheduleShowCommand)
            #expect(try show.parameters()["id"] == .string(id))

            let history = try #require(try CtrlxCLI.parseAsRoot([root, "history", id, "--json"]) as? ScheduleHistoryCommand)
            #expect(try history.parameters()["id"] == .string(id))

            let msg = try #require(try CtrlxCLI.parseAsRoot([
                root, "create-message",
                "--name", "Check",
                "--agent", agentID,
                "--text", "Hello",
                "--every", "15m",
                "--busy-policy", "defer",
                "--max-delay-minutes", "5",
                "--notify-on-completion",
                "--json",
            ]) as? ScheduleCreateMessageCommand)
            let msgParams = try msg.parameters()
            #expect(msgParams["action_type"] == .string("message"))
            #expect(msgParams["agent_id"] == .string(agentID))
            #expect(msgParams["every"] == .string("15m"))
            #expect(msgParams["busy_policy"] == .string("defer"))
            #expect(msgParams["max_delay_minutes"] == .int(5))
            #expect(msgParams["notify_on_completion"] == .bool(true))

            let wf = try #require(try CtrlxCLI.parseAsRoot([
                root, "create-workflow",
                "--name", "Nightly",
                "--workflow", defID,
                "--room-id", roomID,
                "--input", "Run checks",
                "--commit",
                "--acceptance",
                "--daily", "09:30",
                "--json",
            ]) as? ScheduleCreateWorkflowCommand)
            let wfParams = try wf.parameters()
            #expect(wfParams["action_type"] == .string("workflow"))
            #expect(wfParams["definition_id"] == .string(defID))
            #expect(wfParams["room_id"] == .string(roomID))
            #expect(wfParams["commit"] == .bool(true))
            #expect(wfParams["acceptance"] == .bool(true))
            #expect(wfParams["daily"] == .string("09:30"))

            let upd = try #require(try CtrlxCLI.parseAsRoot([root, "update", id, "--revision", "2", "--cron", "0 9 * * 1-5"]) as? ScheduleUpdateCommand)
            #expect(try upd.parameters()["cron"] == .string("0 9 * * 1-5"))

            let en = try #require(try CtrlxCLI.parseAsRoot([root, "enable", id, "--revision", "3", "--reconfirm"]) as? ScheduleEnableCommand)
            #expect(try en.parameters()["reconfirm"] == .bool(true))

            #expect(try CtrlxCLI.parseAsRoot([root, "disable", id, "--revision", "4"]) is ScheduleDisableCommand)
            #expect(try CtrlxCLI.parseAsRoot([root, "delete", id, "--revision", "5"]) is ScheduleDeleteCommand)
            #expect(try CtrlxCLI.parseAsRoot([root, "run-now", id, "--revision", "6"]) is ScheduleRunNowCommand)
        }
    }

    @Test
    func tc26MutuallyExclusiveOrMissingTriggersRejected() throws {
        // Missing trigger on create-message.
        let missing = try ScheduleCreateMessageCommand.parse(["--name", "NoTrigger", "--text", "hi"])
        #expect(throws: ValidationError.self) {
            _ = try missing.parameters()
        }

        // Multiple triggers mutually exclusive.
        let both = try ScheduleCreateMessageCommand.parse(["--name", "Both", "--text", "hi", "--daily", "09:00", "--cron", "0 9 * * *"])
        #expect(throws: ValidationError.self) {
            _ = try both.parameters()
        }

        // Invalid UUID on show.
        let badShow = try ScheduleShowCommand.parse(["not-a-uuid"])
        #expect(throws: ValidationError.self) {
            _ = try badShow.parameters()
        }

        // Orbie schedules subcommands parse cleanly.
        #expect(try CtrlxCLI.parseAsRoot(["orbie", "schedules", "list", "--json"]) is OrbieSchedulesListCommand)
        #expect(try CtrlxCLI.parseAsRoot(["orbie", "schedules", "create-message", "--name", "B", "--agent", "\(UUID().uuidString)/\(UUID().uuidString)", "--text", "hi", "--in", "5m"]) is OrbieSchedulesCreateMessageCommand)

        // R18: create-workflow and update parse --role-bindings-json with AgentWorkflowTarget and help documents exact schema.
        let roleID = UUID().uuidString
        let targetJSON = #"{"\#(roleID)":{"hostID":"\#(UUID().uuidString)","windowID":"\#(UUID().uuidString)","paneID":"\#(UUID().uuidString)"}}"#
        let createWF = try #require(try CtrlxCLI.parseAsRoot([
            "schedule", "create-workflow",
            "--name", "Feature Timer",
            "--workflow", UUID().uuidString,
            "--room-id", UUID().uuidString,
            "--role-bindings-json", targetJSON,
            "--daily", "09:00",
        ]) as? ScheduleCreateWorkflowCommand)
        let createParams = try createWF.parameters()
        #expect(createParams["role_bindings"]?.objectValue?[roleID]?.objectValue?["hostID"] != nil)

        let updateWF = try #require(try CtrlxCLI.parseAsRoot([
            "schedule", "update", UUID().uuidString,
            "--revision", "2",
            "--role-bindings-json", targetJSON,
        ]) as? ScheduleUpdateCommand)
        #expect(try updateWF.parameters()["role_bindings"]?.objectValue?[roleID] != nil)

        let helpText = ScheduleCreateWorkflowCommand.helpMessage()
        #expect(helpText.contains("AgentWorkflowTarget"))
        #expect(!helpText.contains("Agent ID or AgentWorkflowTarget"))
    }
}

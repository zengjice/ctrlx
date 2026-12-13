import ArgumentParser
import Foundation
import Testing
@testable import CtrlxCLI

struct CLIUpgradeCommandTests {
    @Test(arguments: ["status", "install", "update", "reinstall", "uninstall"])
    func agentPluginsAreConfigurationScoped(_ action: String) throws {
        let command = try #require(CtrlxCLI.parseAsRoot(["agent-plugin", action, "codex", "--config-root", "./isolated", "--json"]) as? any LocalRPCCommand)
        #expect(try command.parameters() == ["plugin_id": .string("codex"), "config_root": .string(localCLIPath("./isolated"))])
        #expect(command.options.json && command.timeout >= 120)
        let bad = try #require(CtrlxCLI.parseAsRoot(["agent-plugin", action, "codex", "--pane", "%1"]) as? any LocalRPCCommand)
        #expect(throws: ValidationError.self) { try bad.parameters() }
    }

    @Test
    func hostsUsePairIDsWithoutImplicitPaneTargets() throws {
        #expect(try HostsListCommand.parse([]).parameters().isEmpty)
        let command = try #require(CtrlxCLI.parseAsRoot(["hosts", "workspace", "pair-HK", "--room", "ark"]) as? HostsWorkspaceCommand)
        #expect(try command.parameters() == ["host": .string("pair-HK"), "room": .string("ark")])
        #expect(try HostsWorkspaceCommand.parse([]).parameters() == ["host": .string("local")])
        let bad = try HostsWorkspaceCommand.parse(["pair-HK", "--pane", "%2"])
        #expect(throws: ValidationError.self) { try bad.parameters() }
    }

    @Test
    func forkUsesStableRequestAndVerifiedConversation() throws {
        let request = UUID(), conversation = UUID()
        let command = try #require(CtrlxCLI.parseAsRoot(["agent", "fork", "start", "--request-id", request.uuidString, "--conversation", conversation.uuidString, "--context", "--prompt", "Continue", "--pin", "turn-1"]) as? AgentForkStartCommand)
        let p = try command.parameters()
        #expect(p["request_id"] == .string(request.uuidString) && p["conversation_id"] == .string(conversation.uuidString))
        #expect(p["context"] == .bool(true) && p["inherit_configuration"] == .bool(false))
        #expect(p["pinned_items"] == .array([.string("turn-1")]))
        let native = try AgentForkStartCommand.parse(["--request-id", request.uuidString, "--conversation", conversation.uuidString])
        #expect(try native.parameters()["inherit_configuration"] == .bool(true))
        for flags in [["--pane", "%2"], ["--worktree", "new"], ["--allow-uncommitted"], ["--worktree", "new", "--expected-head", "abc", "--directory", "/repo"]] {
            let bad = try AgentForkStartCommand.parse(["--request-id", request.uuidString, "--conversation", conversation.uuidString] + flags)
            #expect(throws: ValidationError.self) { try bad.parameters() }
        }
    }

    @Test
    func scopedReadCommandsRejectOverrides() throws {
        let id = UUID()
        #expect(try WorkflowStatusCommand.parse(["--invocation", id.uuidString]).parameters() == ["invocationId": .string(id.uuidString)])
        #expect(try AgentCurrentCommand.parse([]).parameters().isEmpty)
        #expect(try AgentForkPrepareCommand.parse([]).parameters().isEmpty)
        let bad = try WorkflowStatusCommand.parse(["--invocation", id.uuidString, "--room", "other"])
        #expect(throws: ValidationError.self) { try bad.parameters() }
    }

    @Test(arguments: ["2026-12-13", "2000-02-29", "clear"])
    func noteCalendarDatesRoundtrip(_ date: String) throws {
        let id = UUID(), revision = UUID()
        let command = try #require(CtrlxCLI.parseAsRoot(["notes", "reminder", id.uuidString, date, "--room", "work", "--revision", revision.uuidString]) as? NotesReminderCommand)
        #expect(try command.parameters()["date"] == (date == "clear" ? .null : .string(date)))
        #expect(try NotesListCommand.parse(["--room", "work", "--due"]).parameters()["due"] == .bool(true))
    }

    @Test(arguments: ["2025-02-29", "2026-13-01", "2026-00-01", "0000-01-01", "2026-2-03", "2026-02-30", "２０２６-12-13", "2026-12-13T00:00:00Z"])
    func noteDatesRejectInvalidCalendarDays(_ date: String) throws {
        let command = try NotesReminderCommand.parse([UUID().uuidString, date, "--revision", UUID().uuidString, "--room", "work"])
        #expect(throws: ValidationError.self) { try command.parameters() }
    }
}

import ArgumentParser
import Foundation
import Testing
@testable import CtrlxCLI

struct OrbieCommandTests {
    @Test
    func readOnlyCommandsPreserveFiltersAndTaskIDs() throws {
        let list = try #require(CtrlxCLI.parseAsRoot(["orbie", "agents", "list", "--query", "音频 project", "--limit", "3", "--since", "2026-11-12T00:00:00Z"]) as? OrbieAgentsListCommand)
        let params = try list.parameters()
        #expect(params["query"] == .string("音频 project") && params["limit"] == .int(3))
        let id = "\(UUID())/\(UUID())"
        let show = try #require(CtrlxCLI.parseAsRoot(["orbie", "agents", "show", id]) as? OrbieAgentsShowCommand)
        #expect(try show.parameters() == ["id": .string(id)])
        #expect(throws: (any Error).self) { try CtrlxCLI.parseAsRoot(["orbie", "agents", "send", id]) }
    }

    @Test(arguments: ["--pane", "--window", "--session"])
    func targetOverridesCannotSelectAnotherAgent(flag: String) throws {
        let list = try OrbieAgentsListCommand.parse([flag, "%1"])
        let show = try OrbieAgentsShowCommand.parse(["\(UUID())/\(UUID())", flag, "%1"])
        #expect(throws: (any Error).self) { try list.parameters() }
        #expect(throws: (any Error).self) { try show.parameters() }
    }

    @Test(arguments: [["--limit", "0"], ["--limit", "13"], ["--since", "yesterday"], ["--query", String(repeating: "猫", count: 86)]])
    func invalidQueriesFailBeforeConnecting(arguments: [String]) throws {
        let command = try OrbieAgentsListCommand.parse(arguments)
        #expect(throws: (any Error).self) { try command.parameters() }
    }

    @Test
    func managementCommandsRetainRequestIdentityAndRevision() throws {
        let id = "\(UUID())/\(UUID())", conversation = UUID().uuidString, message = UUID()
        let send = try OrbieAgentsSendCommand.parse([id, "--conversation-id", conversation, "--runtime-id", "runtime", "--message-id", message.uuidString, "--text", "Do the task"])
        #expect(try send.parameters()["messageID"] == .string(message.uuidString))
        #expect(try send.parameters()["conversationID"] == .string(conversation))
        let run = UUID(), token = UUID()
        let start = try OrbieWorkflowsStartCommand.parse([run.uuidString, "--revision", "3", "--request-id", token.uuidString, "--expires-at", "2026-12-01T00:00:00Z"])
        #expect(try start.parameters()["revision"] == .int(3))
        #expect(try start.parameters()["requestID"] == .string(token.uuidString))
        #expect(throws: (any Error).self) { try OrbieWorkflowsStartCommand.parse([run.uuidString, "--revision", "3"]) }
        #expect(throws: (any Error).self) { try OrbieAgentsSendCommand.parse([id, "--text", "task"]) }
        let restore = try OrbieAgentsRestoreCommand.parse(["creation/\(token)"])
        #expect(try restore.parameters()["id"] == .string("creation/\(token)"))
    }
}

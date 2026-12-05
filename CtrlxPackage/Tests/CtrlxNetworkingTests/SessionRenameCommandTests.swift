import Foundation
import Testing
@testable import CtrlxNetworking

@Suite("RenameTmuxSession command")
struct SessionRenameCommandTests {
    @Test("Command type wraps and round-trips the rename spec")
    func codableRoundTrip() throws {
        let spec = RenameTmuxSession(sessionName: "old name", newName: "new name")
        #expect(spec.commandType == .renameTmuxSession(spec))

        let encoded = try JSONEncoder().encode(spec.commandType)
        let decoded = try JSONDecoder().decode(CommandType.self, from: encoded)
        #expect(decoded == .renameTmuxSession(spec))
        #expect(decoded.requiresResponse)
    }

    @Test("A tab rename can report a conversation warning without failing the tab rename")
    func tabRenameWarning() throws {
        let id = UUID()
        let warning = "Tab renamed. The Agent input is not empty."
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let response = CommandResponseMessage(commandId: id, success: true, agentSessionRenameWarning: warning)
        let received = try decoder.decode(CommandResponseMessage.self, from: encoder.encode(response))
        #expect(received.success)
        #expect(received.agentSessionRenameWarning == warning)
        let legacy = try decoder.decode(CommandResponseMessage.self, from: Data(#"{"commandId":"\#(id)","success":true}"#.utf8))
        #expect(legacy.success)
        #expect(legacy.agentSessionRenameWarning == nil)
    }
}

import ArgumentParser
import Testing
@testable import CtrlxCLI

struct RoomCommandTests {
    @Test(arguments: [
        ["list-rooms", "list-sessions"],
        ["new-room", "new-session"],
        ["select-room", "select-session", "work"],
        ["current-room", "current-session"],
        ["close-room", "close-session", "work"],
        ["room-state", "session-state", "waiting"],
    ])
    func legacyNamesResolveToTheSameCommand(_ names: [String]) throws {
        let arguments = Array(names.dropFirst(2))
        let room = try CtrlxCLI.parseAsRoot([names[0]] + arguments)
        let legacy = try CtrlxCLI.parseAsRoot([names[1]] + arguments)
        #expect(ObjectIdentifier(type(of: room)) == ObjectIdentifier(type(of: legacy)))
    }

    @Test(arguments: ["--room", "--session"])
    func roomTargetUsesTheSameOption(_ flag: String) throws {
        let command = try #require(CtrlxCLI.parseAsRoot(["list-windows", flag, "work", "--json"]) as? ListWindowsCommand)
        #expect(command.options.room == "work")
        #expect(command.options.json)
    }
}

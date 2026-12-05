import ArgumentParser
import Foundation
import Testing
@testable import CtrlxCLI

struct NotesCommandTests {
    @Test(arguments: ["notes", "note"])
    func createUsesExplicitRoomAndStableRetryID(name: String) throws {
        let id = UUID()
        let command = try #require(CtrlxCLI.parseAsRoot([name, "add", "--room", "work", "--id", id.uuidString, "--text", "Remember this", "--image", "picture.png", "--json"]) as? NotesCreateCommand)
        let p = try command.parameters()
        #expect(command.method == "notes.create")
        #expect(p["room"] == .string("work") && p["pane_id"] == nil)
        #expect(p["id"] == .string(id.uuidString) && p["text"] == .string("Remember this"))
        #expect(p["images"] == .array([.string(localCLIPath("picture.png"))]))
        #expect(command.options.json)
    }

    @Test
    func stateChangesKeepCurrentRevisionAndCanonicalStatus() throws {
        let id = UUID(), revision = UUID()
        let command = try #require(CtrlxCLI.parseAsRoot(["notes", "status", id.uuidString, "pending", "--revision", revision.uuidString, "--pane", "%4"]) as? NotesStatusCommand)
        #expect(try command.parameters() == ["pane_id": .string("%4"), "id": .string(id.uuidString), "revision": .string(revision.uuidString), "status": .string("pendingAcceptance")])
        let update = try NotesUpdateCommand.parse([id.uuidString, "--revision", revision.uuidString, "--room", "work", "--content-file", "note.json"])
        #expect(try update.parameters()["content_file"] == .string(localCLIPath("note.json")))
        #expect(throws: (any Error).self) { try NotesDeleteCommand.parse([id.uuidString, "--room", "work"]) }
    }

    @Test(arguments: [
        ["add", "--room", "work", "--text", "one", "--text-file", "two"],
        ["add", "--room", "work", "--content-file", "one", "--image", "two"],
        ["add", "--room", "work"],
        ["add", "--room", "work", "--pane", "%1", "--text", "one"],
    ])
    func invalidWritesFailBeforeConnecting(args: [String]) throws {
        let command = try #require(CtrlxCLI.parseAsRoot(["notes"] + args) as? NotesCreateCommand)
        #expect(throws: ValidationError.self) { try command.parameters() }
    }

    @Test
    func previewsPageAndRejectInvalidLimits() throws {
        let list = try NotesListCommand.parse(["--room", "work", "--status", "done", "--limit", "3", "--offset", "6"])
        #expect(try list.parameters()["limit"] == .int(3) && list.parameters()["status"] == .string("done"))
        for value in ["0", "101"] {
            let bad = try NotesListCommand.parse(["--room", "work", "--limit", value])
            #expect(throws: ValidationError.self) { try bad.parameters() }
        }
        #expect(try CtrlxCLI.parseAsRoot(["notes", "get", UUID().uuidString, "--room", "work"]) is NotesShowCommand)
    }

    @Test
    func cacheAndRelayAreHostScopedAndSpeedTestHasARealisticDeadline() throws {
        let clean = try #require(CtrlxCLI.parseAsRoot(["cache", "clean", "--kind", "network"]) as? CacheCleanCommand)
        #expect(try clean.parameters() == ["kind": .string("network")])
        #expect(try CacheCleanCommand.parse([]).parameters() == ["kind": .string("files")])
        let invalid = try CacheCleanCommand.parse(["--kind", "all", "--room", "remote"])
        #expect(throws: ValidationError.self) { try invalid.parameters() }
        let speed = try #require(CtrlxCLI.parseAsRoot(["relay", "speed-test", "--server", "wss://relay.test"]) as? RelaySpeedTestCommand)
        #expect(speed.timeout > 90 && speed.method == "relay.speedTest")
        #expect(try speed.parameters() == ["server": .string("wss://relay.test")])
        let unsafe = try RelaySpeedTestCommand.parse(["--server", "https://user:password@relay.test"])
        #expect(throws: ValidationError.self) { try unsafe.parameters() }
    }
}

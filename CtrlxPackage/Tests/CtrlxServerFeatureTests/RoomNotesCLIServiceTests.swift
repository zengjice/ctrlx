import CtrlxCommon
import CtrlxNetworking
import Darwin
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct RoomNotesCLIServiceTests {
    @Test(.timeLimit(.minutes(1)))
    func privateSocketCarriesLargeNotesAndAdvertisesTheNewMethods() async throws {
        let body = String(repeating: "Socket body\n", count: 10_000)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            $0[CLIFileReader.self].read = { _, _ in Data(body.utf8) }
        } operation: {
            let f = Fixture(), server = LiveAPISocketServer(), router = LiveAPIRequestRouter()
            let path = "/tmp/ctrlx-notes-cli-\(UUID()).sock", id = UUID()
            let api = f.api
            await server.setRequestHandler { request, peer in
                if RoomNotesCLIService.methods.contains(request.method) {
                    #expect(peer == nil)
                    return await api.handle(request)
                }
                return await router.handleRequest(request)
            }
            try await server.start(socketPath: path)
            do {
                let caps = try await Task.detached { try Self.send(.init(id: "caps", method: "system.capabilities", params: [:]), path: path) }.value
                guard case let .array(methods) = caps.result?["methods"] else { Issue.record("No methods")
                    await server.stop()
                    return
                }
                #expect(methods.contains(.string("notes.get")) && methods.contains(.string("cache.info")) && methods.contains(.string("relay.speedTest")))
                let create = JSONRPCRequest(id: "create", method: "notes.create", params: ["pane_id": .string("%1"), "id": .string(id.uuidString), "text_file": .string("/fixture/body")])
                #expect(try await Task.detached { try Self.send(create, path: path) }.value.ok)
                let read = JSONRPCRequest(id: "read", method: "notes.get", params: ["room": .string(f.room.id.uuidString), "id": .string(id.uuidString)])
                let response = try await Task.detached { try Self.send(read, path: path) }.value
                guard case let .object(note) = response.result?["note"] else { Issue.record("No note")
                    await server.stop()
                    return
                }
                #expect(note["text"] == .string(body))
            } catch {
                await server.stop()
                throw error
            }
            await server.stop()
        }
    }

    @Test
    func fileReadsAreBoundedAndRejectPipesWithoutWaitingForAWriter() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("body"), pipe = directory.appendingPathComponent("pipe")
        try Data("123456".utf8).write(to: file)
        #expect(try await CLIFileReader.liveValue.read(file.path, 6) == Data("123456".utf8))
        await #expect(throws: (any Error).self) { try await CLIFileReader.liveValue.read(file.path, 5) }
        #expect(mkfifo(pipe.path, 0o600) == 0)
        await #expect(throws: (any Error).self) { try await CLIFileReader.liveValue.read(pipe.path, 100) }
    }

    private nonisolated static func send(_ request: JSONRPCRequest, path: String) throws -> JSONRPCResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.ENFILE) }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        path.withCString { value in withUnsafeMutablePointer(to: &address.sun_path) { UnsafeMutableRawPointer($0).copyMemory(from: value, byteCount: path.utf8.count + 1) } }
        let connected = withUnsafePointer(to: &address) { value in value.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard connected == 0 else { throw POSIXError(.ECONNREFUSED) }
        var requestData = try JSONEncoder().encode(request)
        requestData.append(10)
        try requestData.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
                guard count > 0 else { throw POSIXError(.EIO) }
                offset += count
            }
        }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            guard count > 0 else { throw POSIXError(.EIO) }
            if let end = buffer.prefix(count).firstIndex(of: 10) {
                data.append(contentsOf: buffer.prefix(end))
                break
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        return try JSONDecoder().decode(JSONRPCResponse.self, from: data)
    }

    @MainActor
    final private class Fixture {
        let store = AgentNotesStore()
        let room = ResourceRoom(id: UUID(), name: "work", directory: "/fixture")
        let catalog = HostResourceRoomStore()
        init() {
            catalog.restore([room])
        }

        lazy var api = RoomNotesCLIService(store: store, rooms: { [weak self] in self?.catalog.availableSessions ?? [] }, roomForPane: { [weak self] in $0 == "%1" ? self?.room.id : nil })
        func call(_ method: String, _ values: [String: JSONValue] = [:]) async -> JSONRPCResponse {
            let params = method == "rooms" ? values : ["room": .string(room.name)].merging(values) { _, new in new }
            return await api.handle(.init(id: "test", method: "notes." + method, params: params))
        }
    }

    @Test
    func crudStatusAndRevisionChecksUseTheExistingRoomArchive() async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let f = Fixture(), id = UUID()
            #expect(await f.call("rooms").ok)
            let p: [String: JSONValue] = ["id": .string(id.uuidString), "text": .string("First")]
            #expect(await f.call("create", p).ok)
            let revision = f.store.revision
            #expect(await f.call("create", p).ok && f.store.revision == revision)
            let scope = RoomNoteScope(hostID: nil, roomID: f.room.id)
            #expect(AgentNotesStore().notes(for: scope).first?.text == "First")
            for name in ["pendingAcceptance", "done", "active"] {
                let response = await f.call("setStatus", ["id": .string(id.uuidString), "revision": .string(f.store.revision.uuidString), "status": .string(name)])
                #expect(response.ok, "\(response.error?.message ?? "")")
                #expect(f.store.notes(for: scope).first?.status.rawValue == name)
            }
            let stale = await f.call("update", ["id": .string(id.uuidString), "revision": .string(revision.uuidString), "text": .string("Lost update")])
            #expect(!stale.ok && f.store.notes(for: scope).first?.text == "First")
            #expect(await f.call("delete", ["id": .string(id.uuidString), "revision": .string(f.store.revision.uuidString)]).ok)
            #expect(AgentNotesStore().notes(for: scope).isEmpty)
        }
    }

    @Test
    func reminderDatesPreserveRichContentAndRequireCurrentRevision() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let f = Fixture(), id = UUID(), scope = RoomNoteScope(hostID: nil, roomID: f.room.id)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aE1sAAAAASUVORK5CYII="))
            let content = RoomNoteContent(blocks: [.text("Before"), .image(.init(data: png, format: .png)), .text("After")])
            _ = try f.store.apply(.saveContent(id: id, content: content, expectedContent: nil), for: scope)
            let oldRevision = f.store.revision
            let set = await f.call("setReminderDate", ["id": .string(id.uuidString), "revision": .string(oldRevision.uuidString), "date": .string("2000-02-29")])
            #expect(set.ok && f.store.notes(for: scope).first?.content == content)
            let listing = await f.call("list", ["due": .bool(true)])
            #expect(listing.result?["total"] == .int(1))
            if case let .array(notes) = listing.result?["notes"], case let .object(note) = notes.first {
                #expect(note["reminder_date"] == .string("2000-02-29") && note["is_due"] == .bool(true))
            } else {
                Issue.record("Expected due note metadata")
            }
            #expect(await f.call("setReminderDate", ["id": .string(id.uuidString), "revision": .string(oldRevision.uuidString), "date": .null]).ok == false)
            for date in ["2025-02-29", "2026-13-01", "2026-2-03"] {
                #expect(await f.call("setReminderDate", ["id": .string(id.uuidString), "revision": .string(f.store.revision.uuidString), "date": .string(date)]).ok == false)
            }
            #expect(await f.call("setStatus", ["id": .string(id.uuidString), "revision": .string(f.store.revision.uuidString), "status": .string("done")]).ok)
            #expect(await f.call("list", ["due": .bool(true)]).result?["total"] == .int(0))
            #expect(await f.call("setReminderDate", ["id": .string(id.uuidString), "revision": .string(f.store.revision.uuidString), "date": .null]).ok)
            let saved = try #require(f.store.notes(for: scope).first)
            #expect(saved.reminderDate == nil && saved.content == content && saved.status == .done)
        }
    }

    @Test
    func largeBodiesAreReadOnDemandAndListStaysSmall() async throws {
        let body = String(repeating: "正文👩🏽‍💻", count: 20_000)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            $0[CLIFileReader.self].read = { _, _ in Data(body.utf8) }
        } operation: { () async throws in
            let f = Fixture(), id = UUID()
            #expect(await f.call("create", ["id": .string(id.uuidString), "text_file": .string("/fixture/body.txt")]).ok)
            let list = await f.call("list", ["limit": .int(1)])
            #expect(try JSONEncoder().encode(list).count < 2_048)
            let show = await f.call("get", ["id": .string(id.uuidString)])
            guard case let .object(note) = show.result?["note"] else { Issue.record("Missing note")
                return
            }
            #expect(note["text"] == .string(body))
            #expect(try JSONEncoder().encode(show).count > 32 * 1_024)
        }
    }

    @Test
    func richNotesRoundTripAndTextOnlyEditsCannotDropImages() async throws {
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aE1sAAAAASUVORK5CYII="))
        let content = RoomNoteContent(blocks: [.text("Before"), .image(.init(data: png, format: .png)), .text("After")])
        let data = try JSONEncoder().encode(content)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            $0[CLIFileReader.self].read = { _, _ in data }
        } operation: { () async throws in
            let f = Fixture(), id = UUID()
            let create: [String: JSONValue] = ["id": .string(id.uuidString), "content_file": .string("/fixture/note.json")]
            let response = await f.call("create", create)
            #expect(response.ok, "\(response.error?.message ?? "")")
            #expect(await f.call("create", create).ok)
            let show = await f.call("get", ["id": .string(id.uuidString)])
            guard case let .object(note) = show.result?["note"], let exported = note["content"] else { Issue.record("Missing content")
                return
            }
            #expect(try JSONDecoder().decode(RoomNoteContent.self, from: JSONEncoder().encode(exported)) == content)
            #expect(await !f.call("update", ["id": .string(id.uuidString), "revision": .string(f.store.revision.uuidString), "text": .string("Replace")]).ok)
            #expect(f.store.notes(for: .init(hostID: nil, roomID: f.room.id)).first?.content == content)
        }
    }

    @Test
    func aClosedRoomCannotBeRecreatedAfterAwaitingFileIO() async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let f = Fixture()
            await withDependencies {
                $0[CLIFileReader.self].read = { _, _ in
                    await MainActor.run { f.catalog.beginClosing(f.room.id) }
                    return Data("Late draft".utf8)
                }
            } operation: {
                #expect(await !f.call("create", ["id": .string(UUID().uuidString), "text_file": .string("/fixture/draft")]).ok)
            }
            #expect(f.store.notes(for: .init(hostID: nil, roomID: f.room.id)).isEmpty)
        }
    }

    @Test
    func missingTargetsAndInvalidParametersDoNotUseTheActiveRoom() async throws {
        try await withDependencies { $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let f = Fixture()
            let invalid: [[String: JSONValue]] = [[:], ["room": .string("absent")], ["room": .string("work"), "limit": .int(0)], ["room": .string("work"), "status": .string("unknown")], ["room": .string("work"), "pane_id": .string("%1")]]
            for p in invalid {
                #expect(await !f.api.handle(.init(id: "test", method: "notes.list", params: p)).ok)
            }
            #expect(await f.api.handle(.init(id: "test", method: "notes.list", params: ["pane_id": .string("%1")])).ok)
        }
    }
}

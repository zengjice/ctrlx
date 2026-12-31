import CtrlxCore
import CtrlxNetworking
import Darwin
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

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

    @Test("Stale CLI delete and setStatus queued behind an in-flight edit are rejected (R10)")
    func staleRevisionDeleteAndSetStatusQueuedBehindInFlightEditAreRejected() async throws {
        final class Signal: @unchecked Sendable {
            private let condition = NSCondition()
            private var fired = false

            func fire() {
                condition.lock()
                fired = true
                condition.broadcast()
                condition.unlock()
            }

            func wait() {
                condition.lock()
                while !fired {
                    condition.wait()
                }
                condition.unlock()
            }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-cli-r10-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agent-notes.json")
        let baseStorage = RoomNotesStorageClient.fileBacked(url: file)
        let enteredEditSave = Signal()
        let releaseEditSave = Signal()
        let holdNextSave = LockIsolated(false)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: { try baseStorage.load() },
                save: { data in
                    let shouldHold = holdNextSave.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredEditSave.fire()
                        releaseEditSave.wait()
                    }
                    try baseStorage.save(data)
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let f = Fixture()
            let scope = RoomNoteScope(hostID: nil, roomID: f.room.id)
            let noteID = UUID()
            #expect(await f.call("create", ["id": .string(noteID.uuidString), "text": .string("Original")]).ok)
            let staleRevision = f.store.revision
            let access = f.store.access(for: scope)

            holdNextSave.setValue(true)
            let inFlightEdit = Task { @MainActor in
                try await access.perform(.save(id: noteID, text: "Edited concurrently", expectedText: "Original"))
            }
            await Task.detached { enteredEditSave.wait() }.value

            // Queue stale CLI delete and setStatus with the pre-edit revision while the edit is writing.
            let staleDelete = Task { @MainActor in
                await f.call("delete", ["id": .string(noteID.uuidString), "revision": .string(staleRevision.uuidString)])
            }
            let staleStatus = Task { @MainActor in
                await f.call("setStatus", ["id": .string(noteID.uuidString), "revision": .string(staleRevision.uuidString), "status": .string("done")])
            }
            await Task.megaYield()
            releaseEditSave.fire()

            let edited = try await inFlightEdit.value
            let deleteResponse = await staleDelete.value
            let statusResponse = await staleStatus.value

            #expect(edited.first?.text == "Edited concurrently")
            #expect(!deleteResponse.ok)
            #expect(!statusResponse.ok)
            #expect(f.store.notes(for: scope).first?.text == "Edited concurrently")
            #expect(f.store.notes(for: scope).first?.status == .active)

            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: scope).first?.text == "Edited concurrently")
            #expect(reloaded.notes(for: scope).first?.status == .active)

            // Using the fresh revision afterwards succeeds normally.
            #expect(await f.call("setStatus", ["id": .string(noteID.uuidString), "revision": .string(f.store.revision.uuidString), "status": .string("done")]).ok)
            #expect(await f.call("delete", ["id": .string(noteID.uuidString), "revision": .string(f.store.revision.uuidString)]).ok)
            #expect(AgentNotesStore().notes(for: scope).isEmpty)
        }
    }

    @Test("Closing an empty Room while CLI notes.create is queued rejects the write (R12)")
    func closingEmptyRoomWhileCreateIsQueuedRejectsWrite() async throws {
        final class Signal: @unchecked Sendable {
            private let condition = NSCondition()
            private var fired = false

            func fire() {
                condition.lock()
                fired = true
                condition.broadcast()
                condition.unlock()
            }

            func wait() {
                condition.lock()
                while !fired {
                    condition.wait()
                }
                condition.unlock()
            }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-cli-r12-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agent-notes.json")
        let baseStorage = RoomNotesStorageClient.fileBacked(url: file)
        let enteredRoomASave = Signal()
        let releaseRoomASave = Signal()
        let holdNextSave = LockIsolated(true)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: { try baseStorage.load() },
                save: { data in
                    let shouldHold = holdNextSave.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredRoomASave.fire()
                        releaseRoomASave.wait()
                    }
                    try baseStorage.save(data)
                }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let f = Fixture()
            let emptyRoom = ResourceRoom(id: UUID(), name: "empty-room", directory: "/fixture/empty")
            f.catalog.restore([emptyRoom])
            let scopeA = RoomNoteScope(hostID: nil, roomID: f.room.id)
            let scopeEmpty = RoomNoteScope(hostID: nil, roomID: emptyRoom.id)
            f.store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [f.room.id, emptyRoom.id])
            await f.store.flushPersistence()

            let saveA = Task { @MainActor in
                try await f.store.access(for: scopeA).perform(.save(id: UUID(), text: "Keep A", expectedText: nil))
            }
            await Task.detached { enteredRoomASave.wait() }.value

            // Queue CLI create on empty Room B while Room A's write is in flight.
            let queuedCreateB = Task { @MainActor in
                await f.api.handle(.init(
                    id: "create-b",
                    method: "notes.create",
                    params: [
                        "room": .string(emptyRoom.id.uuidString),
                        "id": .string(UUID().uuidString),
                        "text": .string("Orphan note"),
                    ]
                ))
            }
            await Task.megaYield()

            // Close empty Room B (archive revision stays unchanged because B has 0 notes).
            f.catalog.beginClosing(emptyRoom.id)
            f.store.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [f.room.id])
            releaseRoomASave.fire()

            _ = try await saveA.value
            let createBResponse = await queuedCreateB.value
            await f.store.flushPersistence()

            #expect(!createBResponse.ok)
            #expect(f.store.notes(for: scopeA).map(\.text) == ["Keep A"])
            #expect(f.store.notes(for: scopeEmpty).isEmpty)

            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: scopeA).map(\.text) == ["Keep A"])
            #expect(reloaded.notes(for: scopeEmpty).isEmpty)
        }
    }

    @Test("CLI pins target Room UUID before async archive loading finishes across name, pane, and UUID lookups (R14)")
    func cliPinsTargetRoomUUIDBeforeAsyncArchiveLoadFinishes() async throws {
        final class Signal: @unchecked Sendable {
            private let condition = NSCondition()
            private var fired = false

            func fire() {
                condition.lock()
                fired = true
                condition.broadcast()
                condition.unlock()
            }

            func wait() {
                condition.lock()
                while !fired {
                    condition.wait()
                }
                condition.unlock()
            }
        }

        // Subcase 1: Room A replaced by same-named Room B and pane moved to B while load is paused.
        let enteredLoad = Signal()
        let releaseLoad = Signal()
        let holdLoad = LockIsolated(true)
        let box = LockIsolated<Data?>(nil)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: {
                    let shouldHold = holdLoad.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredLoad.fire()
                        releaseLoad.wait()
                    }
                    return box.value
                },
                save: { data in box.setValue(data) }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore(loadsAsynchronously: true)
            await Task.detached { enteredLoad.wait() }.value

            let roomA = ResourceRoom(id: UUID(), name: "work", directory: "/fixture/a")
            let roomB = ResourceRoom(id: UUID(), name: "work", directory: "/fixture/b")
            var currentRooms = [roomA]
            var paneTarget: UUID? = roomA.id
            let api = RoomNotesCLIService(
                store: store,
                rooms: { currentRooms },
                roomForPane: { $0 == "%1" ? paneTarget : nil }
            )

            let byName = Task { @MainActor in
                await api.handle(.init(
                    id: "by-name",
                    method: "notes.create",
                    params: ["room": .string("work"), "id": .string(UUID().uuidString), "text": .string("Name target")]
                ))
            }
            let byPane = Task { @MainActor in
                await api.handle(.init(
                    id: "by-pane",
                    method: "notes.create",
                    params: ["pane_id": .string("%1"), "id": .string(UUID().uuidString), "text": .string("Pane target")]
                ))
            }
            let byUUID = Task { @MainActor in
                await api.handle(.init(
                    id: "by-uuid",
                    method: "notes.create",
                    params: ["room": .string(roomA.id.uuidString), "id": .string(UUID().uuidString), "text": .string("UUID target")]
                ))
            }
            await Task.megaYield()

            // Retarget "work" and "%1" from Room A to Room B before initial load finishes.
            currentRooms = [roomB]
            paneTarget = roomB.id
            releaseLoad.fire()

            let nameReply = await byName.value
            let paneReply = await byPane.value
            let uuidReply = await byUUID.value
            #expect(!nameReply.ok)
            #expect(!paneReply.ok)
            #expect(!uuidReply.ok)
            #expect(store.notes(for: .init(hostID: nil, roomID: roomA.id)).isEmpty)
            #expect(store.notes(for: .init(hostID: nil, roomID: roomB.id)).isEmpty)
            let reloaded = AgentNotesStore()
            #expect(reloaded.notes(for: .init(hostID: nil, roomID: roomA.id)).isEmpty)
            #expect(reloaded.notes(for: .init(hostID: nil, roomID: roomB.id)).isEmpty)
        }

        // Subcase 2: Positive control — when Room A stays open during load, all three lookup modes succeed.
        let enteredPositive = Signal()
        let releasePositive = Signal()
        let holdPositive = LockIsolated(true)
        let positiveBox = LockIsolated<Data?>(nil)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .init(
                load: {
                    let shouldHold = holdPositive.withValue { value in
                        let current = value
                        value = false
                        return current
                    }
                    if shouldHold {
                        enteredPositive.fire()
                        releasePositive.wait()
                    }
                    return positiveBox.value
                },
                save: { data in positiveBox.setValue(data) }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore(loadsAsynchronously: true)
            await Task.detached { enteredPositive.wait() }.value

            let roomA = ResourceRoom(id: UUID(), name: "work", directory: "/fixture/a")
            let api = RoomNotesCLIService(
                store: store,
                rooms: { [roomA] },
                roomForPane: { $0 == "%1" ? roomA.id : nil }
            )
            let byName = Task { @MainActor in
                await api.handle(.init(
                    id: "ok-name",
                    method: "notes.create",
                    params: ["room": .string("work"), "id": .string(UUID().uuidString), "text": .string("OK name")]
                ))
            }
            let byPane = Task { @MainActor in
                await api.handle(.init(
                    id: "ok-pane",
                    method: "notes.create",
                    params: ["pane_id": .string("%1"), "id": .string(UUID().uuidString), "text": .string("OK pane")]
                ))
            }
            let byUUID = Task { @MainActor in
                await api.handle(.init(
                    id: "ok-uuid",
                    method: "notes.create",
                    params: ["room": .string(roomA.id.uuidString), "id": .string(UUID().uuidString), "text": .string("OK uuid")]
                ))
            }
            await Task.megaYield()
            releasePositive.fire()

            #expect(await byName.value.ok)
            #expect(await byPane.value.ok)
            #expect(await byUUID.value.ok)
            #expect(Set(store.notes(for: .init(hostID: nil, roomID: roomA.id)).map(\.text)) == ["OK name", "OK pane", "OK uuid"])
        }
    }
}

import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct RoomNotesTransferTests {
    private func transmit(_ request: ManageRoomNotes, to host: AgentNotesStore, senderID: String = "viewer") throws -> RoomNotesReply {
        let message = WebSocketMessage.command(.init(paneId: "", command: request.commandType))
        #expect(try RelayPayloadLimits.encodeFrame(message).count <= RoomNotesWire.maximumMessageBytes)
        #expect(try RelayPayloadLimits.encryptedFrameBytes(message, senderKeyID: "host-key") <= RelayPayloadLimits.maxWebSocketFrameBytes)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard
            case let .command(command) = try decoder.decode(WebSocketMessage.self, from: RelayPayloadLimits.encodeFrame(message)),
            case let .manageRoomNotes(decoded) = command.command else { throw RoomNotesWire.Failure("Invalid fixture request") }
        let reply = try host.handle(decoded, senderID: senderID)
        let response = WebSocketMessage.commandResponse(.init(commandId: command.id, success: true, roomNotes: reply))
        let bytes = try RelayPayloadLimits.encodeFrame(response)
        #expect(bytes.count <= RoomNotesWire.maximumMessageBytes)
        #expect(try RelayPayloadLimits.encryptedFrameBytes(response, senderKeyID: "host-key") <= RelayPayloadLimits.maxWebSocketFrameBytes)
        guard case let .commandResponse(decodedResponse) = try decoder.decode(WebSocketMessage.self, from: bytes) else { throw RoomNotesWire.Failure("Invalid fixture response") }
        return try #require(decodedResponse.roomNotes)
    }

    private func fixtureNotes() -> [RoomNote] {
        (0..<32).map { index in
            .init(id: UUID(), text: String(repeating: "a", count: 32 * 1_024), createdAt: .distantPast, updatedAt: Date(timeIntervalSince1970: Double(index + 1)))
        }
    }

    @Test("A saved 32 by 32 KiB collection reads, saves and deletes over bounded frames")
    func largeCollectionCRUD() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            let notes = fixtureNotes()
            _ = try host.apply(.importLegacy(notes), for: scope)
            #expect(try RoomNotesWire.encode(notes).count > RelayPlaintextCodec.maximumBytes)
            var readChunks = 0
            var acknowledgements = 0
            let access = RoomNotesAccess.remote(roomID: room, revision: { host.revision }) { request in
                let reply = try transmit(request, to: host)
                if case .chunk = reply {
                    readChunks += 1
                }
                if case .acknowledged = reply {
                    acknowledgements += 1
                }
                return reply
            }
            #expect(try await access.perform(.list) == host.notes(for: scope))
            #expect(readChunks > 1)
            let id = UUID()
            let saved = try await access.perform(.save(id: id, text: "new note", expectedText: nil))
            #expect(saved.count == 33)
            #expect(saved.first?.id == id)
            #expect(acknowledgements == 1)
            let updated = try await access.perform(.save(id: id, text: "updated", expectedText: "new note"))
            #expect(updated.first?.text == "updated")
            #expect(try await access.perform(.delete(id: id)).count == 32)
            #expect(AgentNotesStore().notes(for: scope) == host.notes(for: scope))
        }
    }

    @Test("Existing oversized individual notes remain readable and migrate without truncation")
    func largeLegacyNoteAndLostAcknowledgement() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            var notes = fixtureNotes()
            let large = RoomNote(id: UUID(), text: String(repeating: "👩🏽‍💻\n\"", count: 80_000), createdAt: .distantPast, updatedAt: Date(timeIntervalSince1970: 100))
            notes.append(large)
            var loseConfirmation = true
            var chunks = 0
            let access = RoomNotesAccess.remote(roomID: room, revision: { host.revision }) { request in
                let reply = try transmit(request, to: host)
                if case let .importChunk(_, offset, total, data) = request.operation {
                    chunks += 1
                    if offset + data.count < total, loseConfirmation {
                        #expect(host.notes(for: scope).isEmpty)
                    }
                    if offset + data.count == total, loseConfirmation {
                        throw RoomNotesWire.Failure("Fixture dropped the final confirmation")
                    }
                }
                return reply
            }
            do {
                _ = try await access.perform(.importLegacy(notes))
                Issue.record("The fixture must lose the first confirmation")
            } catch { #expect(error.localizedDescription.contains("Fixture dropped")) }
            #expect(host.notes(for: scope).count == notes.count)
            #expect(chunks > 1)
            try host.delete(notes[0].id, for: scope)
            loseConfirmation = false
            let imported = try await access.perform(.importLegacy(notes))
            #expect(imported.count == notes.count - 1)
            #expect(!imported.contains { $0.id == notes[0].id })
            #expect(imported.first { $0.id == large.id } == large)
            #expect(try await access.perform(.list) == imported)
            #expect(AgentNotesStore().notes(for: scope) == imported)
        }
    }

    @Test("Concurrent readers keep identical snapshot bytes after cache eviction")
    func concurrentReaders() throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID()
            _ = try host.apply(.importLegacy(fixtureNotes()), for: .init(hostID: nil, roomID: room))
            guard
                case let .chunk(first) = try transmit(.init(roomID: room, operation: .list), to: host),
                case let .chunk(second) = try transmit(.init(roomID: room, operation: .list), to: host) else {
                Issue.record("Missing first pages")
                return
            }
            @MainActor
            func finish(_ first: RoomNotesChunk) throws -> Data {
                var data = first.data
                while data.count < first.total {
                    guard case let .chunk(next) = try transmit(.init(roomID: room, operation: .read(offset: data.count, revision: first.revision)), to: host) else {
                        throw RoomNotesWire.Failure("Missing continuation")
                    }
                    data.append(next.data)
                }
                return data
            }
            let complete = try finish(first)
            #expect(try finish(second) == complete)
            #expect(try RoomNotesWire.decode(complete) == host.notes(for: .init(hostID: nil, roomID: room)))
        }
    }

    @Test("Oversized writes fail before sending or mutating Host storage")
    func oversizedWrite() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            var sent = false
            let access = RoomNotesAccess.remote(roomID: room, revision: { host.revision }) { request in
                sent = true
                return try transmit(request, to: host)
            }
            let operation = ManageRoomNotes.Operation.save(id: UUID(), text: String(repeating: "\n", count: RoomNotesWire.maximumMessageBytes), expectedText: nil)
            do { _ = try await access.perform(operation)
                Issue.record("Oversized write should fail")
            } catch { #expect(error.localizedDescription.contains("too large")) }
            #expect(!sent)
            #expect(host.notes(for: scope).isEmpty)
            #expect(throws: RoomNotesWire.Failure.self) {
                try host.handle(.init(roomID: room, operation: operation), senderID: "viewer")
            }
            #expect(host.notes(for: scope).isEmpty)
            #expect(AgentNotesStore().notes(for: scope).isEmpty)
        }
    }

    @Test("A changed collection rejects stale pages; incomplete imports stay private to their sender and Room")
    func staleAndInvalidTransfers() throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID(), otherRoom = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            _ = try host.apply(.importLegacy(fixtureNotes()), for: scope)
            guard case let .chunk(first) = try host.handle(.init(roomID: room, operation: .list), senderID: "viewer") else { Issue.record("Missing first page")
                return
            }
            _ = try host.apply(.save(id: UUID(), text: "new revision", expectedText: nil), for: scope)
            #expect(throws: AgentNotesStore.NoteError.self) { try host.handle(.init(roomID: room, operation: .read(offset: first.data.count, revision: first.revision)), senderID: "viewer") }
            let data = try RoomNotesWire.encode(fixtureNotes()), transfer = UUID()
            let firstPart = data.prefix(RoomNotesWire.chunkBytes)
            _ = try host.handle(.init(roomID: otherRoom, operation: .importChunk(transferID: transfer, offset: 0, total: data.count, data: Data(firstPart))), senderID: "one")
            let end = min(data.count, 2 * RoomNotesWire.chunkBytes)
            let continuation = ManageRoomNotes.Operation.importChunk(transferID: transfer, offset: firstPart.count, total: data.count, data: data.subdata(in: firstPart.count..<end))
            #expect(throws: AgentNotesStore.NoteError.self) { try host.handle(.init(roomID: otherRoom, operation: continuation), senderID: "two") }
            #expect(throws: AgentNotesStore.NoteError.self) { try host.handle(.init(roomID: room, operation: continuation), senderID: "one") }
            #expect(host.notes(for: .init(hostID: nil, roomID: otherRoom)).isEmpty)
        }
    }
}

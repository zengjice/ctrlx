import AppKit
import CtrlxNetworking
import Dependencies
import Testing
@testable import CtrlxCommon
@testable import CtrlxServerFeature

@MainActor
struct RoomNoteStatusTests {
    @Test("Pending acceptance survives edits, reloads and chunked sharing without changing note identity", arguments: [false, true])
    func persistenceAndSharing(images: Bool) async throws {
        let preferences = PreferencesService.inMemory()
        let storage = RoomNotesStorageClient.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = storage
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore(), roomID = UUID(), noteID = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: roomID)
            var content = RoomNoteContent(text: "Ready for acceptance")
            if images {
                let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 3, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                try content.blocks.append(.image(.init(data: #require(bitmap.representation(using: .png, properties: [:])), format: .png)))
            }
            _ = try store.apply(.saveContent(id: noteID, content: content, expectedContent: nil), for: scope)
            try store.save("Neighbor", for: scope)
            let order = store.notes(for: scope).map(\.id)
            let access = RoomNotesAccess.remote(roomID: roomID, revision: { store.revision }, supportsStatus: { true }) {
                try store.handle($0, senderID: "viewer")
            }
            let pending = try await access.perform(.setStatus(id: noteID, status: .pendingAcceptance))
            #expect(pending.map(\.id) == order)
            let note = try #require(pending.first { $0.id == noteID })
            #expect(note.status == .pendingAcceptance && !note.isCompleted && note.content == content)
            #expect(note.pendingAcceptanceAt != nil && note.completedAt == nil)
            #expect(AgentNotesStore().notes(for: scope) == pending)
            let archive = try #require(try storage.load())
            #expect(preferences.data(AgentNotesStore.storageKey) == nil)
            #expect(try (JSONSerialization.jsonObject(with: archive) as? [String: Any])?["version"] as? Int == 5)
            let revision = store.revision
            #expect(try await access.perform(.setStatus(id: noteID, status: .pendingAcceptance)) == pending)
            #expect(store.revision == revision)

            let edited = images ? RoomNoteContent(blocks: content.blocks + [.text(" verified")]) : RoomNoteContent(text: content.plainText + " verified")
            let saved = try await access.perform(.saveContent(id: noteID, content: edited, expectedContent: content))
            #expect(saved.first { $0.id == noteID }?.status == .pendingAcceptance)
            #expect(saved.first { $0.id == noteID }?.pendingAcceptanceAt == note.pendingAcceptanceAt)
            let importedScope = RoomNoteScope(hostID: nil, roomID: UUID())
            let imported = try store.apply(.importLegacy(saved), for: importedScope)
            #expect(imported.first { $0.id == noteID }?.status == .pendingAcceptance)

            let done = try await access.perform(.setStatus(id: noteID, status: .done))
            #expect(done.first { $0.id == noteID }?.status == .done)
            #expect(done.first { $0.id == noteID }?.pendingAcceptanceAt == nil)
            #expect(done.first { $0.id == noteID }?.content == edited)
            let restored = try await access.perform(.setCompleted(id: noteID, completed: false))
            let active = try #require(restored.first { $0.id == noteID })
            #expect(active.status == .active && active.content == edited && active.createdAt == note.createdAt)
            #expect(active.pendingAcceptanceAt == nil && active.completedAt == nil)
            #expect(AgentNotesStore().notes(for: scope) == restored)
        }
    }

    @Test("Old notes retain active/Done status and unsupported Hosts receive no new-state writes")
    func compatibility() async throws {
        for completedAt in [nil, Date.distantPast] as [Date?] {
            let old = RoomNote(id: UUID(), text: "Existing note", createdAt: .distantPast, updatedAt: .distantPast, completedAt: completedAt)
            let decoded = try JSONDecoder().decode(RoomNote.self, from: JSONEncoder().encode(old))
            #expect(decoded.pendingAcceptanceAt == nil)
            #expect(decoded.status == (completedAt == nil ? .active : .done))
        }
        var sent = false
        let access = RoomNotesAccess.remote(roomID: UUID(), revision: { nil }) { _ in
            sent = true
            return .acknowledged
        }
        let pending = RoomNote(id: UUID(), text: "Keep locally", createdAt: .distantPast, updatedAt: .distantPast, pendingAcceptanceAt: .distantPast)
        for operation in [ManageRoomNotes.Operation.setStatus(id: pending.id, status: .pendingAcceptance), .importLegacy([pending])] {
            await #expect(throws: RoomNotesWire.Failure.self) { try await access.perform(operation) }
        }
        #expect(!sent)
        #expect(RoomNoteStatus.active.next == .pendingAcceptance)
        #expect(RoomNoteStatus.pendingAcceptance.next == .done)
        #expect(RoomNoteStatus.done.next == .active)
    }

    @Test("Fan hit selection reaches every stable card center, regardless of the previously raised card", arguments: [3, 5, 7])
    func fanHitSelection(count: Int) {
        for index in (0..<count).reversed() {
            let position = AgentNoteFanPosition(index: index, count: count, width: 780)
            #expect(AgentNoteFanPosition.index(atX: 390 + position.x, count: count, width: 780) == index)
        }
        #expect(AgentNoteFanPosition.index(atX: 0, count: 0, width: 780) == nil)
    }

    @Test("Status buttons keep priority over adjacent card centers, including rotated cards")
    func statusButtonHitSelection() {
        let size = CGSize(width: 780, height: 320)
        let x = AgentNoteFanPosition.cardSize.width / 2 - AgentNoteFanPosition.statusButtonInset - AgentNoteFanPosition.statusButtonSize / 2
        let y = -AgentNoteFanPosition.statusButtonInset - AgentNoteFanPosition.statusButtonSize / 2
        for index in 0..<7 {
            let position = AgentNoteFanPosition(index: index, count: 7, width: size.width)
            let angle = position.angle * .pi / 180
            let point = CGPoint(
                x: size.width / 2 + position.x + x * cos(angle) - y * sin(angle),
                y: size.height / 2 + position.y + AgentNoteFanPosition.cardSize.height / 2 + x * sin(angle) + y * cos(angle)
            )
            #expect(AgentNoteFanPosition.index(at: point, count: 7, size: size) == index)
            if index == 3 {
                #expect(AgentNoteFanPosition.index(atX: point.x, count: 7, width: size.width) == 4)
            }
        }
    }
}

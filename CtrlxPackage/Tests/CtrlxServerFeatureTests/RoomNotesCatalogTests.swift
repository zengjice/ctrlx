import AppKit
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxServerFeature

@MainActor
struct RoomNotesCatalogTests {
    @Test("Cold lists transfer metadata only; previews and selected content are bounded and cached")
    func lazyLoading() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID(), cache = RoomNotesMemoryCache()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            let image = try noisyImage()
            for index in 0..<3 {
                _ = try host.apply(.saveContent(id: UUID(), content: .init(blocks: [.text("Note \(index)"), .image(image)]), expectedContent: nil), for: scope)
            }
            var calls = 0, bytes = 0, inFlight = 0, peak = 0
            var operations: [ManageRoomNotes.Operation] = []
            @MainActor
            func access() -> RoomNotesAccess {
                .remote(roomID: room, revision: { host.revision }, supportsStatus: { true }, supportsSync: { true }, supportsCatalog: { true }, cache: cache) { request in
                    calls += 1
                    operations.append(request.operation)
                    inFlight += 1
                    peak = max(peak, inFlight)
                    defer { inFlight -= 1 }
                    try await Task.sleep(for: .milliseconds(5))
                    let reply = try await host.handleRequest(request, senderID: "viewer")
                    let frame = try RelayPayloadLimits.encodeFrame(.commandResponse(.init(commandId: UUID(), success: true, roomNotes: reply)))
                    #expect(frame.count <= RoomNotesWire.maximumMessageBytes)
                    bytes += frame.count
                    return reply
                }
            }
            let viewer = access()
            let list = try await viewer.load(.list)
            #expect(calls == 1 && bytes < 8_192)
            #expect(list.notes.map(\.id) == host.notes(for: scope).map(\.id))
            print("NOTES_CATALOG cold list: requests=\(calls) download=\(bytes)")
            let summary = try #require(list.notes.first)
            calls = 0
            bytes = 0
            let thumbnail = try #require(try await viewer.thumbnail(summary))
            #expect(calls == 1 && thumbnail.data.count <= 96 * 1_024 && thumbnail.data.count < image.data.count)
            #expect(thumbnail.format == .jpeg)
            calls = 0
            bytes = 0
            let note = try await viewer.content(summary)
            #expect(note == host.notes(for: scope).first)
            #expect(calls > 1 && peak > 1 && peak <= 4)
            #expect(operations.compactMap {
                if case let .content(id, _, _) = $0 {
                    id
                } else {
                    nil
                }
            }.allSatisfy { $0 == summary.id })
            print("NOTES_CATALOG selected body: requests=\(calls) download=\(bytes) concurrent=\(peak)")
            calls = 0
            bytes = 0
            let reopened = access()
            #expect(try await reopened.content(summary) == note)
            #expect(try await reopened.thumbnail(summary) == thumbnail)
            #expect(calls == 0)
            let changed = try await reopened.load(.setStatus(id: note.id, status: .pendingAcceptance))
            #expect(calls == 2 && bytes < 8_192)
            let pending = try #require(changed.notes.first)
            #expect(try await reopened.content(pending).status == .pendingAcceptance)
            #expect(calls == 2)
            calls = 0
            bytes = 0
            let edited = RoomNoteContent(blocks: note.content.blocks + [.text(" edited")])
            let saved = try await reopened.load(.saveContent(id: note.id, content: edited, expectedContent: note.content))
            #expect(calls == 2 && bytes < 8_192)
            #expect(try await reopened.content(#require(saved.notes.first)).content == edited)
            #expect(calls == 2)
            print("NOTES_CATALOG save: requests=\(calls) download=\(bytes)")
        }
    }

    @Test("Content reads survive status changes but reject changed/deleted bodies and retired connections", arguments: ["status", "edit", "delete", "disconnect"])
    func interruptedRead(change: String) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID(), id = UUID(), cache = RoomNotesMemoryCache()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            let content = RoomNoteContent(text: String(repeating: "large text ", count: 90_000))
            _ = try host.apply(.saveContent(id: id, content: content, expectedContent: nil), for: scope)
            var changed = false
            let access = RoomNotesAccess.remote(roomID: room, revision: { host.revision }, supportsCatalog: { true }, cache: cache) { request in
                let reply = try await host.handleRequest(request, senderID: "viewer")
                if case .content = request.operation, !changed {
                    changed = true
                    switch change {
                    case "status": _ = try host.apply(.setStatus(id: id, status: .done), for: scope)
                    case "edit": _ = try host.apply(.save(id: id, text: "new content", expectedText: content.plainText), for: scope)
                    case "delete": _ = try host.apply(.delete(id: id), for: scope)
                    default: cache.reset()
                    }
                }
                return reply
            }
            let summary = try #require(try await access.load(.list).notes.first)
            if change == "status" {
                #expect(try await access.content(summary).content == content)
                let current = try #require(try await access.load(.list).notes.first)
                #expect(try await access.content(current).status == .done)
            } else {
                do { _ = try await access.content(summary)
                    Issue.record("Interrupted content must not open or enter the cache")
                } catch { #expect(!error.localizedDescription.isEmpty) }
                #expect(cache.known(roomID: room).isEmpty)
            }
        }
    }

    @Test("Permanent delete removes every status and image body from disk and the Viewer cache", arguments: RoomNoteStatus.allCases)
    func permanentDelete(status: RoomNoteStatus) async throws {
        let preferences = PreferencesService.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID(), id = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            let content = try RoomNoteContent(blocks: [.text("Delete me"), .image(noisyImage())])
            _ = try host.apply(.saveContent(id: id, content: content, expectedContent: nil), for: scope)
            _ = try host.apply(.setStatus(id: id, status: status), for: scope)
            _ = try host.save("Keep neighbor", for: scope)
            let cache = RoomNotesMemoryCache()
            let access = RoomNotesAccess.remote(roomID: room, revision: { host.revision }, supportsCatalog: { true }, cache: cache) {
                try await host.handleRequest($0, senderID: "viewer")
            }
            let summary = try #require(try await access.load(.list).notes.first { $0.id == id })
            _ = try await access.content(summary)
            let result = try await access.load(.delete(id: id))
            #expect(result.notes.count == 1 && result.notes.allSatisfy { $0.id != id })
            #expect(AgentNotesStore().notes(for: scope).map(\.text) == ["Keep neighbor"])
            #expect(cache.known(roomID: room).allSatisfy { $0.id != id })
            do { _ = try await access.content(summary)
                Issue.record("Deleted content must not be served")
            } catch { #expect(!error.localizedDescription.isEmpty) }
        }
    }

    @Test("Old Hosts use existing reads without new commands; Room caches never cross identities")
    func compatibility() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID(), cache = RoomNotesMemoryCache()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            _ = try host.save("Legacy", for: scope)
            var calls = 0
            let access = RoomNotesAccess.remote(roomID: room, revision: { host.revision }, supportsSync: { true }, cache: cache) { request in
                calls += 1
                return try host.handle(request, senderID: "viewer")
            }
            let summary = try #require(try await access.load(.list).notes.first)
            #expect(try await access.content(summary).text == "Legacy")
            #expect(calls == 1)
            #expect(cache.note(summary, roomID: UUID()) == nil)
            cache.reset()
            #expect(cache.note(summary, roomID: room) == nil)
        }
    }

    @Test("Old Host filtered first pages reuse downloaded images beyond the 32-note cache limit", arguments: [false, true], ["allActive", "allDone", "activeAfterDone", "doneAfterActive", "pendingAfterDone"])
    func largeLegacyFirstPage(incremental: Bool, scenario: String) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID(), cache = RoomNotesMemoryCache()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            let images = try (0..<40).map { try noisyImage(side: 128, seed: UInt32($0 + 42)) }
            let showingDone = scenario == "allDone" || scenario == "doneAfterActive"
            let notes = (0..<40).map { index in
                let done = scenario == "allDone" || (scenario == "activeAfterDone" || scenario == "pendingAfterDone") && index < 33 || scenario == "doneAfterActive" && index >= 33
                return RoomNote(
                    id: UUID(),
                    text: "Note \(index)[Image]",
                    createdAt: .distantPast,
                    updatedAt: Date(timeIntervalSince1970: Double(40 - index)),
                    richContent: .init(blocks: [.text("Note \(index)"), .image(images[index])]),
                    completedAt: done ? .distantPast : nil,
                    pendingAcceptanceAt: scenario == "pendingAfterDone" && index >= 33 ? .distantPast : nil
                )
            }
            _ = try host.apply(.importLegacy(notes), for: scope)
            var calls = 0, downloaded = 0
            let access = RoomNotesAccess.remote(roomID: room, revision: { host.revision }, supportsStatus: { true }, supportsSync: { incremental }, cache: cache) { request in
                calls += 1
                switch request.operation {
                case .catalog,
                     .content,
                     .thumbnail: Issue.record("New read commands must not reach an old Host")
                default: break
                }
                let reply = try host.handle(request, senderID: "viewer")
                let frame = try RelayPayloadLimits.encodeFrame(.commandResponse(.init(commandId: UUID(), success: true, roomNotes: reply)))
                #expect(frame.count <= RoomNotesWire.maximumMessageBytes)
                downloaded += frame.count
                return reply
            }
            let loaded = try await access.load(.list)
            #expect(loaded.notes.map(\.id) == notes.map(\.id))
            #expect(cache.known(roomID: room).count == 32)
            let initialCalls = calls, initialBytes = downloaded
            let visible = Array(loaded.notes.filter { $0.isCompleted == showingDone }.prefix(7))
            #expect(visible.count == 7)
            for summary in visible {
                let original = try #require(notes.first { $0.id == summary.id }?.content.images.first)
                let preview = try #require(try await access.thumbnail(summary))
                #expect(preview == (await original.makePreview()))
                #expect(preview.format == .jpeg && preview.data.count <= 96 * 1_024)
            }
            #expect(calls == initialCalls && downloaded == initialBytes)
            print("NOTES_LEGACY first-page incremental=\(incremental) scenario=\(scenario): extraRequests=\(calls - initialCalls) extraDownload=\(downloaded - initialBytes)")
            for done in [false, true] {
                for summary in loaded.notes.filter({ $0.isCompleted == done }).dropFirst(28).prefix(7) {
                    let original = try #require(notes.first { $0.id == summary.id }?.content.images.first)
                    let preview = try await access.thumbnail(summary)
                    #expect(preview == (await original.makePreview()))
                }
            }
            #expect(calls == initialCalls && downloaded == initialBytes)
            let selected = try #require(visible.first)
            let original = try #require(notes.first { $0.id == selected.id })
            let opened = try await access.content(selected)
            #expect(opened.content == original.content)
            let afterOpening = calls
            #expect(try await access.content(selected).content == original.content)
            #expect(try await access.thumbnail(selected) == (await original.content.images.first?.makePreview()))
            #expect(calls == afterOpening)
        }
    }

    @Test("Batch admission preserves the list front under the byte budget and retains single-note LRU behavior")
    func bodyCacheBudget() async throws {
        let room = UUID(), cache = RoomNotesMemoryCache()
        let image = RoomNoteImage(data: Data(repeating: 42, count: 4 * 1_024 * 1_024), format: .png)
        let notes = (0..<40).map { index in
            RoomNote(
                id: UUID(),
                text: "Note \(index)[Image]",
                createdAt: .distantPast,
                updatedAt: .distantPast,
                richContent: .init(blocks: [.text("Note \(index)"), .image(image)])
            )
        }
        try await cache.remember(notes, roomID: room, epoch: cache.epoch)
        let retained = cache.known(roomID: room)
        #expect(retained.count < 32)
        #expect(retained.reduce(0) { $0 + $1.text.utf8.count + $1.content.images.reduce(0) { $0 + $1.data.count } } <= 64 * 1_024 * 1_024)
        for note in notes.prefix(7) {
            #expect(cache.note(.init(note), roomID: room)?.content == note.content)
        }
        let oldest = try #require(notes.last)
        #expect(cache.note(.init(oldest), roomID: room) == nil)
        try await cache.remember([oldest], roomID: room, epoch: cache.epoch)
        #expect(cache.note(.init(oldest), roomID: room)?.content == oldest.content)
        #expect(cache.note(.init(notes[0]), roomID: room)?.content == notes[0].content)
    }

    @Test("Catalog pagination is deterministic after cache eviction and rejects a changed revision")
    func catalogPages() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            let notes = (0..<400).map { RoomNote(id: UUID(), text: String(repeating: "x", count: 600), createdAt: .distantPast, updatedAt: .distantPast.addingTimeInterval(Double($0))) }
            _ = try host.apply(.importLegacy(notes), for: scope)
            let command = ManageRoomNotes(roomID: room, operation: .catalog(offset: 0, revision: nil))
            guard case let .chunk(first) = try await host.handleRequest(command, senderID: "viewer") else { Issue.record("Missing catalog")
                return
            }
            #expect(first.total > RoomNotesWire.chunkBytes)
            for _ in 0..<33 {
                _ = try await host.handleRequest(.init(roomID: UUID(), operation: .catalog(offset: 0, revision: nil)), senderID: "other")
            }
            #expect(try await host.handleRequest(command, senderID: "viewer") == .chunk(first))
            _ = try host.apply(.setStatus(id: notes[0].id, status: .done), for: scope)
            await #expect(throws: (any Error).self) {
                try await host.handleRequest(.init(roomID: room, operation: .catalog(offset: first.data.count, revision: first.revision)), senderID: "viewer")
            }
        }
    }

    @Test("Local access also evicts a permanently deleted body")
    func localDeletion() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
            _ = try host.save("Delete local body", for: scope)
            let access = host.access(for: scope)
            let summary = try #require(try await access.load(.list).notes.first)
            #expect(try await access.content(summary).text == "Delete local body")
            _ = try await access.load(.delete(id: summary.id))
            await #expect(throws: (any Error).self) { try await access.content(summary) }
        }
    }

    @Test("Pending acceptance cards use gray paper while active cards retain their color")
    func pendingPaper() throws {
        _ = NSApplication.shared
        @MainActor
        func saturation(status: RoomNoteStatus) throws -> CGFloat {
            var note = RoomNote(id: UUID(), text: "Paper", createdAt: .distantPast, updatedAt: .distantPast)
            note.pendingAcceptanceAt = status == .pendingAcceptance ? .distantPast : nil
            let host = NSHostingView(rootView: AgentNoteCard(note: .init(note), colorIndex: 0, thumbnail: { _ in nil }).environment(\.colorScheme, .light))
            host.frame = .init(origin: .zero, size: AgentNoteFanPosition.cardSize)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let color = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
            return max(color.redComponent, color.greenComponent, color.blueComponent) - min(color.redComponent, color.greenComponent, color.blueComponent)
        }
        #expect(try saturation(status: .pendingAcceptance) < 0.015)
        #expect(try saturation(status: .active) > 0.03)
    }

    private func noisyImage(side: Int = 700, seed: UInt32 = 42) throws -> RoomNoteImage {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try #require(bitmap.bitmapData)
        var state = seed
        for index in 0..<(bitmap.bytesPerRow * bitmap.pixelsHigh) {
            state = 1_664_525 &* state &+ 1_013_904_223
            bytes[index] = UInt8(truncatingIfNeeded: state >> 16)
        }
        return try .init(data: #require(bitmap.representation(using: .png, properties: [:])), format: .png)
    }
}

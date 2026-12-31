import AppKit
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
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
            #expect(calls > 1 && peak > 1 && peak <= 2)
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
            #expect(reopened.cachedCatalog()?.notes == list.notes)
            #expect(try await reopened.load(.list).notes == list.notes)
            #expect(try await reopened.content(summary) == note)
            #expect(try await reopened.thumbnail(summary) == thumbnail)
            #expect(calls == 0)
            reopened.invalidateCatalog()
            #expect(reopened.cachedCatalog() == nil)
            #expect(try await reopened.load(.list).notes == list.notes)
            #expect(calls == 1)
            calls = 0
            bytes = 0
            let changed = try await reopened.load(.setStatus(id: note.id, status: .pendingAcceptance))
            #expect(calls == 1 && bytes < 8_192)
            let pending = try #require(changed.notes.first)
            #expect(try await reopened.content(pending).status == .pendingAcceptance)
            #expect(calls == 1)
            calls = 0
            bytes = 0
            let edited = RoomNoteContent(blocks: note.content.blocks + [.text(" edited")])
            let saved = try await reopened.load(.saveContent(id: note.id, content: edited, expectedContent: note.content))
            #expect(calls == 1 && bytes < 8_192)
            #expect(try await reopened.content(#require(saved.notes.first)).content == edited)
            #expect(calls == 1)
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

    @Test("Older Hosts returning acknowledged fall back to catalog fetch, while multi-page inline catalogs paginate cleanly")
    func inlineCatalogFallbackAndMultiPage() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID(), cache = RoomNotesMemoryCache()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            let id = try #require(try host.save("Initial", for: scope))

            // Simulate an older Host that ignores `returnCatalog` and replies `.acknowledged`.
            var oldHostCalls = 0
            let oldHostAccess = RoomNotesAccess.remote(roomID: room, revision: { host.revision }, supportsStatus: { true }, supportsCatalog: { true }, cache: cache) { request in
                oldHostCalls += 1
                let stripped = ManageRoomNotes(roomID: request.roomID, operation: request.operation, returnCatalog: nil)
                return try await host.handleRequest(stripped, senderID: "viewer")
            }
            let afterOldStatus = try await oldHostAccess.load(.setStatus(id: id, status: .pendingAcceptance))
            #expect(oldHostCalls == 2)
            #expect(afterOldStatus.notes.first?.status == .pendingAcceptance)

            // Multi-page (> 256 KiB) inline catalog on a new Host uses chunk 0 from the write reply and fetches remaining chunks.
            let bulkNotes = (0..<400).map {
                RoomNote(id: UUID(), text: String(repeating: "x", count: 600), createdAt: .distantPast, updatedAt: .distantPast.addingTimeInterval(Double($0)))
            }
            _ = try host.apply(.importLegacy(bulkNotes), for: scope)
            var catalogOffsets: [Int] = []
            var totalCalls = 0
            let newHostAccess = RoomNotesAccess.remote(roomID: room, revision: { host.revision }, supportsStatus: { true }, supportsCatalog: { true }, cache: cache) { request in
                totalCalls += 1
                if case let .catalog(offset, _) = request.operation {
                    catalogOffsets.append(offset)
                }
                return try await host.handleRequest(request, senderID: "viewer")
            }
            let updated = try await newHostAccess.load(.setStatus(id: bulkNotes[0].id, status: .done))
            #expect(updated.notes.count == 401)
            #expect(!catalogOffsets.contains(0))
            #expect(!catalogOffsets.isEmpty)
            #expect(totalCalls == 1 + catalogOffsets.count)
        }
    }

    @Test("Concurrent thumbnail requests are capped at two in flight and cancel cleanly")
    func thumbnailConcurrencyBound() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID(), cache = RoomNotesMemoryCache()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            for index in 0..<6 {
                let img = try noisyImage(side: 128, seed: UInt32(index + 10))
                _ = try host.apply(.saveContent(id: UUID(), content: .init(blocks: [.text("Card \(index)"), .image(img)]), expectedContent: nil), for: scope)
            }
            var inFlight = 0
            var peak = 0
            var thumbCalls = 0
            let access = RoomNotesAccess.remote(roomID: room, revision: { host.revision }, supportsCatalog: { true }, cache: cache) { request in
                if case .thumbnail = request.operation {
                    thumbCalls += 1
                    inFlight += 1
                    peak = max(peak, inFlight)
                    defer { inFlight -= 1 }
                    try await Task.sleep(for: .milliseconds(25))
                }
                return try await host.handleRequest(request, senderID: "viewer")
            }
            let list = try await access.load(.list).notes
            try #require(list.count == 6)

            let tasks = list.map { summary in
                Task { try await access.thumbnail(summary) }
            }
            var previews: [RoomNoteImage?] = []
            for task in tasks {
                try await previews.append(task.value)
            }
            #expect(previews.compactMap(\.self).count == 6)
            #expect(thumbCalls == 6)
            #expect(peak == 2)

            // Re-requesting cached thumbnails does not touch the network.
            for summary in list {
                _ = try await access.thumbnail(summary)
            }
            #expect(thumbCalls == 6)

            // Cancelling a queued thumbnail waiter and resetting the cache while two slots
            // are held must unwind cleanly and allow a new connection to acquire slots.
            cache.reset()
            var heldContinuations: [CheckedContinuation<Void, Never>] = []
            defer {
                for continuation in heldContinuations {
                    continuation.resume()
                }
            }
            var blockedIDs: Set<UUID> = []
            var blockedStarted = 0
            let blockedAccess = RoomNotesAccess.remote(roomID: room, revision: { host.revision }, supportsCatalog: { true }, cache: cache) { request in
                if case let .thumbnail(id, _) = request.operation, blockedIDs.contains(id) {
                    blockedStarted += 1
                    await withCheckedContinuation { continuation in
                        heldContinuations.append(continuation)
                    }
                }
                return try await host.handleRequest(request, senderID: "viewer")
            }
            let freshList = try await blockedAccess.load(.list).notes
            blockedIDs = [freshList[0].id, freshList[1].id]
            let slotOne = Task { try await blockedAccess.thumbnail(freshList[0]) }
            let slotTwo = Task { try await blockedAccess.thumbnail(freshList[1]) }
            for _ in 0..<200 where blockedStarted < 2 {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(blockedStarted == 2)

            let queued = Task { try await blockedAccess.thumbnail(freshList[2]) }
            try await Task.sleep(for: .milliseconds(15))
            queued.cancel()
            await #expect(throws: CancellationError.self) {
                try await queued.value
            }

            cache.reset()
            for continuation in heldContinuations {
                continuation.resume()
            }
            heldContinuations.removeAll()
            _ = try? await slotOne.value
            _ = try? await slotTwo.value

            let recoveredAccess = RoomNotesAccess.remote(roomID: room, revision: { host.revision }, supportsCatalog: { true }, cache: cache) { request in
                try await host.handleRequest(request, senderID: "viewer")
            }
            let recoveredList = try await recoveredAccess.load(.list).notes
            #expect(try await recoveredAccess.thumbnail(recoveredList[2]) != nil)
        }
    }

    @Test("Oversized escaped image notes fail locally with zero chunks while near-limit legal notes save in both write modes")
    func oversizedEscapedImagesFailBeforeSendingChunks() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            var state: UInt32 = 0x9E3779B9
            var bytes = Data(count: 6_228_827)
            bytes.withUnsafeMutableBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for index in 0..<raw.count {
                    state = 1_664_525 &* state &+ 1_013_904_223
                    ptr[index] = UInt8(truncatingIfNeeded: state >> 24)
                }
            }
            let oversizedImage = RoomNoteImage(data: bytes, format: .png)
            let oversized = RoomNoteContent(blocks: [.image(oversizedImage), .text("\n"), .image(oversizedImage)])
            let legalImage = RoomNoteImage(data: bytes.prefix(6_050_000), format: .png)
            let legal = RoomNoteContent(blocks: [.image(legalImage), .text("\n"), .image(legalImage)])

            for incremental in [true, false] {
                let host = AgentNotesStore(), room = UUID(), cache = RoomNotesMemoryCache()
                var sentRequests = 0
                let access = RoomNotesAccess.remote(
                    roomID: room,
                    revision: { host.revision },
                    supportsSync: { incremental },
                    supportsCatalog: { true },
                    cache: cache
                ) { request in
                    sentRequests += 1
                    return try await host.handleRequest(request, senderID: "viewer")
                }

                await #expect(throws: RoomNotesWire.Failure.self) {
                    _ = try await access.load(.saveContent(id: UUID(), content: oversized, expectedContent: nil))
                }
                #expect(sentRequests == 0)

                let noteID = UUID()
                let saved = try await access.load(.saveContent(id: noteID, content: legal, expectedContent: nil))
                #expect(sentRequests > 0)
                #expect(saved.notes.count == 1)
                #expect(saved.notes.first?.id == noteID)
            }
        }
    }

    @Test("Host read cache evicts closed rooms and deleted notes while reusing cached identities across status edits")
    func readCacheEvictionAndReuse() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore()
            var rooms: [UUID] = []
            for index in 0..<12 {
                let room = UUID()
                rooms.append(room)
                let scope = RoomNoteScope(hostID: nil, roomID: room)
                let image = try noisyImage(side: 96, seed: UInt32(index + 50))
                let noteID = UUID()
                _ = try host.apply(.saveContent(id: noteID, content: .init(blocks: [.text("Room \(index)"), .image(image)]), expectedContent: nil), for: scope)
                let catalogReply = try await host.handleRequest(.init(roomID: room, operation: .catalog(offset: 0, revision: nil)), senderID: "viewer")
                if index == 0, case let .chunk(chunk) = catalogReply {
                    let summaries = try await RoomNotesCoding.catalog(chunk.data)
                    let summary = try #require(summaries.first)
                    _ = try await host.handleRequest(.init(roomID: room, operation: .content(id: summary.id, contentID: summary.contentID, offset: 0)), senderID: "viewer")
                }
            }
            let beforeClose = await host.readCacheDiagnostics()
            #expect(beforeClose.identityScopeCount == 12)
            #expect(beforeClose.identityNoteCount == 12)
            #expect(beforeClose.cachedEntryCount >= 13)
            #expect(beforeClose.cachedEntryBytes > 0)

            // Closing all rooms via reconcile must evict identities and cached payloads without reading empty catalogs.
            host.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [])
            await host.flushPersistence()
            let afterClose = await host.readCacheDiagnostics()
            #expect(afterClose.identityScopeCount == 0)
            #expect(afterClose.identityNoteCount == 0)
            #expect(afterClose.cachedEntryCount == 0)
            #expect(afterClose.cachedEntryBytes == 0)

            // Status-only edits reuse cached identities; acknowledged-only and CLI deletions evict dead entries.
            let activeRoom = UUID()
            host.reconcile(hostID: nil, livePanes: [], resourceRoomIDs: [activeRoom])
            await host.flushPersistence()
            let activeScope = RoomNoteScope(hostID: nil, roomID: activeRoom)
            let noteA = UUID(), noteB = UUID()
            let imageA = try noisyImage(side: 64, seed: 201)
            let imageB = try noisyImage(side: 64, seed: 202)
            let contentB = RoomNoteContent(blocks: [.text("B"), .image(imageB)])
            _ = try host.apply(.saveContent(id: noteA, content: .init(blocks: [.text("A"), .image(imageA)]), expectedContent: nil), for: activeScope)
            _ = try host.apply(.saveContent(id: noteB, content: contentB, expectedContent: nil), for: activeScope)

            _ = try await host.handleRequest(.init(roomID: activeRoom, operation: .catalog(offset: 0, revision: nil)), senderID: "viewer")
            let afterCatalog = await host.readCacheDiagnostics()
            #expect(afterCatalog.identityScopeCount == 1)
            #expect(afterCatalog.identityNoteCount == 2)

            _ = try host.apply(.setStatus(id: noteB, status: .pendingAcceptance), for: activeScope)
            _ = try await host.handleRequest(.init(roomID: activeRoom, operation: .catalog(offset: 0, revision: nil)), senderID: "viewer")
            let afterStatus = await host.readCacheDiagnostics()
            #expect(afterStatus.identityDigestComputations == afterCatalog.identityDigestComputations)

            // Delete noteA via acknowledged-only wire request (no catalog rebuild).
            let ackReply = try await host.handleRequest(.init(roomID: activeRoom, operation: .delete(id: noteA)), senderID: "viewer")
            #expect(ackReply == .acknowledged)
            let afterAckDelete = await host.readCacheDiagnostics()
            #expect(afterAckDelete.identityNoteCount == 1)
            _ = try await host.handleRequest(.init(roomID: activeRoom, operation: .catalog(offset: 0, revision: nil)), senderID: "viewer")
            #expect(await host.readCacheDiagnostics().identityDigestComputations == afterCatalog.identityDigestComputations)

            // Replace noteB's image content -> must invalidate cached identity and recompute once.
            let imageB2 = try noisyImage(side: 64, seed: 203)
            _ = try host.apply(.saveContent(id: noteB, content: .init(blocks: [.text("B2"), .image(imageB2)]), expectedContent: contentB), for: activeScope)
            _ = try await host.handleRequest(.init(roomID: activeRoom, operation: .catalog(offset: 0, revision: nil)), senderID: "viewer")
            #expect(await host.readCacheDiagnostics().identityDigestComputations == afterCatalog.identityDigestComputations + 1)

            // Delete the last note via direct store mutation (CLI path) without reading catalog.
            _ = try host.apply(.delete(id: noteB), for: activeScope)
            let afterLastDelete = await host.readCacheDiagnostics()
            #expect(afterLastDelete.identityScopeCount == 0)
            #expect(afterLastDelete.identityNoteCount == 0)
            #expect(afterLastDelete.cachedEntryCount == 0)
            #expect(afterLastDelete.cachedEntryBytes == 0)
        }
    }

    @Test("Local thumbnail access verifies image identity across status changes, replacements and refreshes")
    func localThumbnailVerifiesImageIdentity() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let noteID = UUID()
            let imageA = try noisyImage(side: 64, seed: 301)
            let imageB = try noisyImage(side: 64, seed: 302)
            let originalContent = RoomNoteContent(blocks: [.text("Original"), .image(imageA)])
            _ = try host.apply(.saveContent(id: noteID, content: originalContent, expectedContent: nil), for: scope)

            let access = host.access(for: scope)
            let summaryA = try #require(try await access.load(.list).notes.first)
            #expect(try await access.thumbnail(summaryA) == imageA)

            // Status-only change keeps the same first image and succeeds with the existing summary.
            _ = try host.apply(.setStatus(id: noteID, status: .pendingAcceptance), for: scope)
            #expect(try await access.thumbnail(summaryA) == imageA)

            // Replacing text and first image rejects the stale summary instead of returning image B.
            _ = try host.apply(.saveContent(id: noteID, content: .init(blocks: [.text("Replaced"), .image(imageB)]), expectedContent: originalContent), for: scope)
            await #expect(throws: RoomNotesWire.Failure.self) {
                _ = try await access.thumbnail(summaryA)
            }

            // Refreshing the catalog returns a summary that loads image B cleanly.
            let summaryB = try #require(try await access.load(.list).notes.first)
            #expect(try await access.thumbnail(summaryB) == imageB)

            // Deleting the note also rejects the stale summary.
            _ = try host.apply(.delete(id: noteID), for: scope)
            await #expect(throws: RoomNotesWire.Failure.self) {
                _ = try await access.thumbnail(summaryB)
            }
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
            host.frame = .init(origin: .zero, size: .init(width: 240, height: 180))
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

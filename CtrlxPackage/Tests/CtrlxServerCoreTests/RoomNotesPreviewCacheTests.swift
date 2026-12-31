@testable import CtrlxServerCore
import AppKit
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import Testing
@testable import CtrlxCore

@MainActor
struct RoomNotesPreviewCacheTests {
    @Test("Filtered previews survive original-body eviction under the 64 MiB budget")
    func byteBudget() async throws {
        let cache = RoomNotesMemoryCache(), room = UUID()
        let image = try image()
        let text = String(repeating: "budget ", count: 450_000)
        let notes = (0..<40).map { index in
            RoomNote(
                id: UUID(),
                text: text + "[Image]",
                createdAt: .distantPast,
                updatedAt: .distantPast,
                richContent: .init(blocks: [.text(text), .image(image)]),
                completedAt: index < 33 ? .distantPast : nil,
                pendingAcceptanceAt: index == 33 ? .distantPast : nil
            )
        }
        let summaries = await RoomNotesCoding.summaries(notes)
        try await cache.remember(notes, roomID: room, epoch: cache.epoch)
        let bodies = cache.known(roomID: room)
        #expect(bodies.count < 32)
        #expect(bodies.reduce(0) { $0 + $1.text.utf8.count + $1.content.images.reduce(0) { $0 + $1.data.count } } <= 64 * 1_024 * 1_024)
        try await cache.preparePreviews(notes, summaries: summaries, roomID: room, epoch: cache.epoch)
        for summary in summaries.filter({ !$0.isCompleted }).prefix(7) {
            #expect(cache.note(summary, roomID: room) == nil)
            let preview = cache.preview(summary, roomID: room)
            #expect(preview.cached && preview.image?.format == .jpeg)
            #expect((preview.image?.data.count ?? Int.max) <= 96 * 1_024)
        }
        cache.reconcile([], roomID: room)
        for summary in summaries {
            #expect(!cache.preview(summary, roomID: room).cached)
        }
    }

    @Test("Retired connections cannot repopulate preview data after rendering finishes")
    func resetDuringRendering() async throws {
        let image = try image(), room = UUID()
        let note = RoomNote(
            id: UUID(),
            text: "Image",
            createdAt: .distantPast,
            updatedAt: .distantPast,
            richContent: .init(blocks: [.image(image)])
        )
        let summary = RoomNoteSummary(note)
        let rendering = LockIsolated(false)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        try await withDependencies {
            $0[RoomNoteThumbnailClient.self].preview = { image in
                rendering.setValue(true)
                _ = await gate.stream.first { _ in true }
                return image
            }
        } operation: {
            let cache = RoomNotesMemoryCache()
            let epoch = cache.epoch
            let work = Task { try await cache.preparePreviews([note], summaries: [summary], roomID: room, epoch: epoch) }
            defer { work.cancel() }
            for _ in 0..<100 where !rendering.value {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(rendering.value)
            cache.reset()
            gate.continuation.yield()
            do { try await work.value
                Issue.record("A retired preview must be rejected")
            } catch { #expect(error is ViewerRelayClientError) }
            #expect(!cache.preview(summary, roomID: room).cached)
        }
    }

    private func image() throws -> RoomNoteImage {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try #require(bitmap.bitmapData)
        bytes.initialize(repeating: 100, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        return try .init(data: #require(bitmap.representation(using: .png, properties: [:])), format: .png)
    }
}

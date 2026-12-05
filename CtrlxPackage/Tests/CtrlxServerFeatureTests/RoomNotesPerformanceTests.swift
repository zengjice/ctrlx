import AppKit
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import ImageIO
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxServerFeature

@MainActor
struct RoomNotesPerformanceTests {
    @Test("Thumbnail rendering is bounded and reused across unrelated UI updates")
    func thumbnails() async throws {
        let original = try image()
        let preview = try #require(await RoomNoteThumbnailClient.liveValue.render(original))
        let source = try #require(CGImageSourceCreateWithData(preview as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect((properties[kCGImagePropertyPixelWidth] as? Int ?? 0) == 400)
        #expect((properties[kCGImagePropertyPixelHeight] as? Int ?? 0) == 400)
        #expect(await RoomNoteThumbnailClient.liveValue.render(.init(data: Data([1]), format: .png)) == nil)
        let renders = LockIsolated(0)
        try await withDependencies {
            $0[RoomNoteThumbnailClient.self].render = { _ in renders.withValue { $0 += 1 }
                return preview
            }
        } operation: {
            _ = NSApplication.shared
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 300, height: 200), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            @MainActor
            func root(_ image: RoomNoteImage, label: String) -> some View {
                HStack { RoomNoteThumbnail(image: image)
                    Text(label)
                }
            }
            let hosting = NSHostingView(rootView: root(original, label: "Active"))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.contentView = nil
                window.close()
            }
            for _ in 0..<100 where renders.value == 0 {
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(renders.value == 1)
            for label in ["Hovered", "Pending Acceptance", "Selected"] {
                hosting.rootView = root(original, label: label)
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            #expect(renders.value == 1)
            let replacement = RoomNoteImage(data: original.data + Data([0]), format: original.format)
            hosting.rootView = root(replacement, label: "Changed image")
            for _ in 0..<100 where renders.value < 2 {
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(renders.value == 2)
        }
    }

    @Test("State and text-only edits reuse image bodies and take two bounded requests")
    func incrementalTransfers() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            let image = try image()
            for index in 0..<3 {
                _ = try host.apply(.saveContent(id: UUID(), content: .init(blocks: [.text("Note \(index)"), .image(image)]), expectedContent: nil), for: scope)
            }
            var calls = 0, uploaded = 0, downloaded = 0
            let access = RoomNotesAccess.remote(roomID: room, revision: { host.revision }, supportsStatus: { true }, supportsSync: { true }) { request in
                calls += 1
                let outgoing = try RelayPayloadLimits.encodeFrame(.command(.init(paneId: "", command: request.commandType)))
                #expect(outgoing.count <= RoomNotesWire.maximumMessageBytes)
                uploaded += outgoing.count
                let reply = try host.handle(request, senderID: "viewer")
                let incoming = try RelayPayloadLimits.encodeFrame(.commandResponse(.init(commandId: UUID(), success: true, roomNotes: reply)))
                #expect(incoming.count <= RoomNotesWire.maximumMessageBytes)
                downloaded += incoming.count
                return reply
            }
            let loaded = try await access.update(.list, [])
            let note = try #require(loaded.notes.first)
            #expect(loaded.notes == host.notes(for: scope))
            #expect(loaded.revision == host.revision)
            calls = 0
            uploaded = 0
            downloaded = 0
            var start = ContinuousClock.now
            let changed = try await access.update(.setStatus(id: note.id, status: .pendingAcceptance), loaded.notes)
            print("NOTES_OPTIMIZED status: requests=\(calls) upload=\(uploaded) download=\(downloaded) elapsed=\(start.duration(to: .now))")
            #expect(calls == 2 && uploaded < 8_192 && downloaded < 8_192)
            #expect(changed.notes == host.notes(for: scope) && changed.revision == host.revision)
            calls = 0
            uploaded = 0
            downloaded = 0
            let edited = RoomNoteContent(blocks: note.content.blocks + [.text(" text edit")])
            start = .now
            let saved = try await access.update(.saveContent(id: note.id, content: edited, expectedContent: note.content), changed.notes)
            print("NOTES_OPTIMIZED save: requests=\(calls) upload=\(uploaded) download=\(downloaded) elapsed=\(start.duration(to: .now))")
            #expect(calls == 2 && uploaded < 8_192 && downloaded < 8_192)
            #expect(saved.notes == host.notes(for: scope) && saved.revision == host.revision)
            #expect(saved.notes.first?.content == edited && saved.notes.first?.status == .pendingAcceptance)
        }
    }

    @Test("Measure the existing image-note status and save transfer costs")
    func baseline() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            let image = try image()
            for index in 0..<3 {
                _ = try host.apply(.saveContent(id: UUID(), content: .init(blocks: [.text("Note \(index)"), .image(image)]), expectedContent: nil), for: scope)
            }
            var calls = 0, uploaded = 0, downloaded = 0
            let access = RoomNotesAccess.remote(roomID: room, revision: { host.revision }, supportsStatus: { true }) { request in
                calls += 1
                uploaded += try RelayPayloadLimits.encodeFrame(.command(.init(paneId: "", command: request.commandType))).count
                let reply = try host.handle(request, senderID: "viewer")
                downloaded += try RelayPayloadLimits.encodeFrame(.commandResponse(.init(commandId: UUID(), success: true, roomNotes: reply))).count
                return reply
            }
            let notes = try await access.perform(.list)
            let note = try #require(notes.first)
            calls = 0
            uploaded = 0
            downloaded = 0
            var start = ContinuousClock.now
            _ = try await access.perform(.setStatus(id: note.id, status: .pendingAcceptance))
            print("NOTES_BASELINE status: requests=\(calls) upload=\(uploaded) download=\(downloaded) elapsed=\(start.duration(to: .now))")
            calls = 0
            uploaded = 0
            downloaded = 0
            let edited = RoomNoteContent(blocks: note.content.blocks + [.text(" text edit")])
            start = .now
            _ = try await access.perform(.saveContent(id: note.id, content: edited, expectedContent: note.content))
            print("NOTES_BASELINE save: requests=\(calls) upload=\(uploaded) download=\(downloaded) elapsed=\(start.duration(to: .now))")
        }
    }

    private func image() throws -> RoomNoteImage {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 512, pixelsHigh: 512, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try #require(bitmap.bitmapData)
        var state: UInt32 = 7
        for index in 0..<(bitmap.bytesPerRow * bitmap.pixelsHigh) {
            state = state &* 1_664_525 &+ 1_013_904_223
            bytes[index] = index % 4 == 3 ? 255 : UInt8(truncatingIfNeeded: state >> 24)
        }
        return try .init(data: #require(bitmap.representation(using: .png, properties: [:])), format: .png)
    }
}

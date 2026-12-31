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
@Suite(.serialized)
struct RoomNoteImageTests {
    private func image(padding: Int = 0) throws -> RoomNoteImage {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for x in 0..<32 {
            for y in 0..<20 {
                bitmap.setColor(.systemTeal, atX: x, y: y)
            }
        }
        var data = try #require(bitmap.representation(using: .png, properties: [:]))
        data.append(Data(count: padding))
        return .init(data: data, format: .png)
    }

    @Test("Inline text and images retain order, original bytes, Unicode and responsive display bounds")
    func nativeContent() throws {
        let image = try image()
        let content = RoomNoteContent(blocks: [.text("前👩🏽‍💻"), .image(image), .text("\n后")])
        let attributed = RoomNoteRichText.attributed(content, width: 20)
        #expect(attributed.string == "前👩🏽‍💻\u{FFFC}\n后")
        #expect(try RoomNoteRichText.content(attributed) == content)
        let position = ("前👩🏽‍💻" as NSString).length
        let attachment = try #require(attributed.attribute(.attachment, at: position, effectiveRange: nil) as? NSTextAttachment)
        let original = attributed.attributedSubstring(from: .init(location: position, length: 1))
        let repeated = NSMutableAttributedString(attributedString: original)
        repeated.append(original)
        #expect(try RoomNoteRichText.content(repeated).images == [image, image])
        #expect(attachment.bounds.width <= 20)
        #expect(RoomNoteRichText.resizeAttachments(attributed, width: 10))
        #expect(attachment.bounds.width <= 10)
        #expect(try RoomNoteRichText.content(attributed) == content)
        let representations = try RoomNoteClipboardClient.representations(content)
        #expect(try RoomNoteClipboardClient.decode(custom: representations[RoomNoteClipboardClient.contentType], rtfd: nil, image: { nil }) == content)
        let rtfd = representations["com.apple.flat-rtfd"]
        #expect(rtfd != nil)
        #expect(try RoomNoteClipboardClient.decode(custom: nil, rtfd: rtfd, image: { nil }) == content)
    }

    @Test("Native image paste replaces the selected range and supports copy, undo and redo")
    func nativePaste() async throws {
        let pasted = try RoomNoteContent(blocks: [.image(image())])
        var copied: RoomNoteContent?
        try await withDependencies {
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { true }, read: { pasted }, write: { copied = $0 })
        } operation: {
            try await withMainSerialExecutor {
                _ = NSApplication.shared
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let editor = AgentNoteNativeTextView(frame: .init(x: 0, y: 0, width: 500, height: 300))
                editor.allowsUndo = true
                editor.isRichText = true
                editor.string = "左👩🏽‍💻右"
                window.contentView = editor
                defer { window.contentView = nil
                    window.close()
                }
                await Task.megaYield()
                editor.setSelectedRange(.init(location: ("左👩🏽‍💻" as NSString).length, length: 0))
                editor.paste(nil)
                let expected = RoomNoteContent(blocks: [.text("左👩🏽‍💻")] + pasted.blocks + [.text("右")])
                #expect(try RoomNoteRichText.content(editor.attributedString()) == expected)
                editor.selectAll(nil)
                editor.copy(nil)
                #expect(copied == expected)
                try #require(editor.undoManager).undo()
                #expect(editor.string == "左👩🏽‍💻右")
                try #require(editor.undoManager).redo()
                #expect(try RoomNoteRichText.content(editor.attributedString()) == expected)
            }
        }
    }

    @Test("An image-only note stays open on save failure, retries, reloads and protects its archive from older Hosts", arguments: [false, true])
    func imageOnlyEditorSave(failFirst: Bool) async throws {
        let content = try RoomNoteContent(blocks: [.image(image())])
        let preferences = PreferencesService.inMemory()
        let storage = RoomNotesStorageClient.inMemory()
        try await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[RoomNotesStorageClient.self] = storage
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { true }, read: { content }, write: { _ in })
        } operation: {
            _ = NSApplication.shared
            let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let source = store.access(for: scope)
            var shouldFail = failFirst
            let access = RoomNotesAccess(revision: source.revision) { operation in
                if case .saveContent = operation, shouldFail {
                    shouldFail = false
                    throw AgentNotesStore.NoteError("Host disconnected")
                }
                return try await source.perform(operation)
            }
            var finish: ((Bool) async -> Bool)?
            var closed = false
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RoomNotesView(access: access, title: "Image Room", newNote: true, registerClose: { finish = $0 }, close: { closed = true }))
            window.contentView = host
            defer { window.contentView = nil
                window.close()
            }
            func editor(_ view: NSView) -> AgentNoteNativeTextView? {
                (view as? AgentNoteNativeTextView) ?? view.subviews.lazy.compactMap { editor($0) }.first
            }
            for _ in 0..<100 where editor(host) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            let textView = try #require(editor(host))
            textView.paste(nil)
            await Task.megaYield()
            let save = try #require(finish)
            if failFirst {
                #expect(await save(false) == false)
                #expect(!closed && store.notes(for: scope).isEmpty)
                #expect(try RoomNoteRichText.content(textView.attributedString()) == content)
            }
            #expect(await save(false))
            #expect(closed)
            let saved = try #require(store.notes(for: scope).first)
            #expect(saved.content == content && saved.richContent == content)
            #expect(AgentNotesStore().notes(for: scope).first == saved)
            let data = try #require(try storage.load())
            #expect(preferences.data(AgentNotesStore.storageKey) == nil)
            #expect(try (JSONSerialization.jsonObject(with: data) as? [String: Any])?["version"] as? Int == 3)
            #expect(throws: AgentNotesStore.NoteError.self) {
                try store.apply(.save(id: saved.id, text: "old Viewer replacement", expectedText: saved.text), for: scope)
            }
            #expect(AgentNotesStore().notes(for: scope).first == saved)
        }
    }

    @Test("Large image notes cross bounded frames atomically, reject stale changes and retry idempotently")
    func remoteTransfer() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore(), room = UUID(), id = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            let content = try RoomNoteContent(blocks: [.text("A"), .image(image(padding: 700_000)), .text("B")])
            var chunks = 0
            let access = RoomNotesAccess.remote(roomID: room, revision: { store.revision }) { request in
                if case .writeChunk = request.operation {
                    chunks += 1
                }
                return try self.transmit(request, store: store)
            }
            let operation = ManageRoomNotes.Operation.saveContent(id: id, content: content, expectedContent: nil)
            let saved = try await access.perform(operation)
            #expect(chunks > 1 && saved.first?.content == content)
            #expect(AgentNotesStore().notes(for: scope) == saved)
            let revision = store.revision
            #expect(try await access.perform(operation) == saved)
            #expect(store.revision == revision)
            let changed = try RoomNoteContent(blocks: [.image(image()), .text("new")])
            _ = try await access.perform(.saveContent(id: id, content: changed, expectedContent: content))
            do {
                _ = try await access.perform(.saveContent(id: id, content: content, expectedContent: content))
                Issue.record("A stale image editor must not overwrite the newer content")
            } catch { #expect(error.localizedDescription.contains("changed")) }
            #expect(store.notes(for: scope).first?.content == changed)
        }
    }

    @Test("Old Hosts receive no image commands, and image bodies stay out of diagnostics")
    func compatibilityAndPrivacy() async throws {
        let content = try RoomNoteContent(blocks: [.text("SECRET_IMAGE_TEXT"), .image(image())])
        let room = UUID()
        var sent = false
        let access = RoomNotesAccess.remote(roomID: room, revision: { nil }, supportsImages: { false }) { _ in
            sent = true
            return .acknowledged
        }
        do {
            _ = try await access.perform(.saveContent(id: UUID(), content: content, expectedContent: nil))
            Issue.record("An old Host must be gated")
        } catch { #expect(error.localizedDescription.contains("Update")) }
        #expect(!sent)
        for operation in [ManageRoomNotes.Operation.saveContent(id: UUID(), content: content, expectedContent: nil), .writeChunk(transferID: UUID(), offset: 0, total: 17, data: Data("SECRET_IMAGE_TEXT".utf8))] {
            let summary = ManageRoomNotes(roomID: room, operation: operation).commandType.diagnosticDescription
            #expect(!summary.contains("SECRET_IMAGE_TEXT"))
        }
    }

    @Test("Rich copy uses the injected clipboard and plain-text writes clear older image representations")
    func isolatedClipboard() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("room-note-clipboard-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let content = try RoomNoteContent(blocks: [.text("copy"), .image(image())])
        for clipboard in [ClipboardClient.previewValue, .fileBacked(path: root.appendingPathComponent("clipboard").path)] {
            let client = withDependencies { $0[ClipboardClient.self] = clipboard } operation: { RoomNoteClipboardClient.liveValue }
            try client.write(content)
            #expect(client.hasContent())
            #expect(try client.read() == content)
            #expect(clipboard.getString() == content.plainText)
            clipboard.setString("new plain text")
            #expect(client.hasContent())
            #expect(try client.read() == RoomNoteContent(text: "new plain text"))
        }
    }

    private func transmit(_ request: ManageRoomNotes, store: AgentNotesStore) throws -> RoomNotesReply {
        let message = WebSocketMessage.command(.init(paneId: "", command: request.commandType))
        let bytes = try RelayPayloadLimits.encodeFrame(message)
        #expect(bytes.count <= RoomNotesWire.maximumMessageBytes)
        #expect(try RelayPayloadLimits.encryptedFrameBytes(message, senderKeyID: "host-key") <= RelayPayloadLimits.maxWebSocketFrameBytes)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(WebSocketMessage.self, from: bytes)
        guard case let .command(command) = decoded, case let .manageRoomNotes(request) = command.command else { throw RoomNotesWire.Failure("Invalid request") }
        let reply = try store.handle(request, senderID: "viewer")
        let response = WebSocketMessage.commandResponse(.init(commandId: command.id, success: true, roomNotes: reply))
        #expect(try RelayPayloadLimits.encodeFrame(response).count <= RoomNotesWire.maximumMessageBytes)
        return reply
    }
}

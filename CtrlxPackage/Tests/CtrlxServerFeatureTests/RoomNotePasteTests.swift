import AppKit
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct RoomNotePasteTests {
    private func image() throws -> RoomNoteImage {
        try .init(data: #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII=")), format: .png)
    }

    @Test("Copied notes paste text and every image into the Workflow task and Mac Agent", arguments: [false, true], [false, true])
    func nativePaste(rtfdOnly: Bool, imageOnly: Bool) async throws {
        let first = try image()
        let second = RoomNoteImage(data: first.data + Data([0]), format: .png)
        let content = imageOnly ? RoomNoteContent(blocks: [.image(first)]) : RoomNoteContent(blocks: [.text("前🙂"), .image(first), .text("\n中"), .image(second), .text("后")])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-note-paste-test-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var clipboard = ClipboardClient.fileBacked(path: root.appendingPathComponent("clipboard").path)
        let writer = withDependencies { $0[ClipboardClient.self] = clipboard } operation: { RoomNoteClipboardClient.liveValue }
        try writer.write(content)
        if rtfdOnly {
            let getData = clipboard.getData
            clipboard.getData = { $0 == RoomNoteClipboardClient.contentType ? nil : getData($0) }
        }
        try await withDependencies { $0[ClipboardClient.self] = clipboard } operation: {
            try await withMainSerialExecutor {
                _ = NSApplication.shared
                let input = AgentWorkflowTextInput.TextView()
                input.isRichText = false
                input.string = "left right"
                input.setSelectedRange(.init(location: 5, length: 0))
                var sources: [AgentWorkflowImageSource] = []
                input.receive = { sources = $0 }
                input.pasteError = { Issue.record("Unexpected paste failure: \($0)") }
                input.paste(nil)
                #expect(input.string == "left " + content.plainText + "right")
                #expect(sources.count == content.images.count)
                for (source, expected) in zip(sources, content.images) {
                    #expect(try await source.load().data == expected.data)
                }

                let terminal = CtrlxServerFeature.InteractiveTerminalView(frame: .init(x: 0, y: 0, width: 500, height: 300))
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = terminal
                defer { window.contentView = nil
                    window.close()
                }
                try #require(window.makeFirstResponder(terminal.terminalView))
                var note: RoomNoteContent?
                var keys: [TmuxKey] = []
                terminal.onNotePaste = { note = $0 }
                terminal.onInput = { keys += $0 }
                terminal.feed(byteArray: Array("selected output".utf8)[...])
                terminal.terminalView.selectAll(nil)
                #expect(terminal.terminalView.getSelection() != nil)
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9))
                #expect(terminal.performKeyEquivalent(with: event))
                #expect(note == content)
                #expect(keys.isEmpty)
                #expect(terminal.terminalView.getSelection() == nil)
                note = nil
                terminal.terminalView.selectAll(nil)
                try #require(NSApp.sendAction(#selector(NSText.paste(_:)), to: window.firstResponder, from: nil))
                #expect(note == content)
                #expect(keys.isEmpty)
                #expect(terminal.terminalView.getSelection() == nil)
                clipboard.setString("plain text")
                note = nil
                #expect(terminal.performKeyEquivalent(with: event))
                #expect(note == nil)
                #expect(keys == [.text("plain text")])
            }
        }
    }

    @Test("Terminal paste retains image order, bytes and separators and stops after a failed command")
    func orderedPaste() async throws {
        let image = try image()
        let content = RoomNoteContent(blocks: [.text("前\n"), .image(image), .text("后"), .image(image)])
        var sent: [RoomNoteTerminalPaste.Item] = []
        try await RoomNoteTerminalPaste.send(content) { sent.append($0) }
        let prepared = ClipboardImage(data: image.data, format: .png)
        #expect(sent == [.text("前\n"), .text(" "), .image(prepared), .text(" "), .text("后"), .text(" "), .image(prepared), .text(" ")])
        sent = []
        await #expect(throws: RoomNotesWire.Failure.self) {
            try await RoomNoteTerminalPaste.send(content) { item in
                sent.append(item)
                if case .image = item {
                    throw RoomNotesWire.Failure("Disconnected")
                }
            }
        }
        #expect(sent == [.text("前\n"), .text(" "), .image(prepared)])
        sent = []
        await #expect(throws: RoomNotesWire.Failure.self) {
            try await RoomNoteTerminalPaste.send(.init(blocks: [.text(String(repeating: "x", count: PasteTerminalText.maximumUTF8Bytes + 1)), .image(image)])) { sent.append($0) }
        }
        #expect(sent.isEmpty)
        await #expect(throws: RoomNotesWire.Failure.self) {
            try await RoomNoteTerminalPaste.send(.init(blocks: [.image(image), .text("\u{1b}[201~")])) { sent.append($0) }
        }
        #expect(sent.isEmpty)
        await #expect(throws: RoomNotesWire.Failure.self) {
            try await RoomNotePasteClient.liveValue.localPastes(.init(blocks: [.image(image), .text("\u{1b}[201~")]))
        }
    }

    @Test("Host paste writes real image files, preserving note text and the original image")
    func localFiles() async throws {
        let image = try image()
        let content = RoomNoteContent(blocks: [.text("prefix"), .image(image), .text("suffix")])
        let parts = try await RoomNotePasteClient.liveValue.localPastes(content)
        let text = parts.joined()
        let expression = try NSRegularExpression(pattern: "ctrlx-drop-[A-F0-9-]{36}")
        let match = try #require(expression.matches(in: text, range: .init(location: 0, length: (text as NSString).length)).last)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent((text as NSString).substring(with: match.range))
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("note-image-1.png")
        #expect(try Data(contentsOf: file) == image.data)
        #expect(try parts == ["prefix", " ", #require(DroppedPathFormatter.format(urls: [file])), " ", "suffix"])
    }
}

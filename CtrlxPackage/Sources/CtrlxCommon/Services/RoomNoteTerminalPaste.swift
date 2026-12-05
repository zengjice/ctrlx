import CtrlxNetworking
import Foundation

public enum RoomNoteTerminalPaste {
    public enum Item: Equatable, Sendable {
        case text(String)
        case image(ClipboardImage)
    }

    public static func validate(_ content: RoomNoteContent) throws {
        try content.validate()
        let text = content.blocks.compactMap { block -> String? in
            if case let .text(text) = block {
                return text
            }
            return nil
        }.joined()
        guard text.utf8.count <= PasteTerminalText.maximumUTF8Bytes else { throw RoomNotesWire.Failure("Clipboard text exceeds 64 KiB.") }
        guard !text.contains("\u{1b}[201~") else { throw RoomNotesWire.Failure("Clipboard text contains a paste-end control sequence.") }
    }

    /// Prepare every image before sending input, then preserve text/image order
    /// using the same bounded file-drop commands as ordinary image paste.
    @MainActor
    public static func send(_ content: RoomNoteContent, command: (Item) async throws -> Void) async throws {
        let commands = try await Task.detached(priority: .userInitiated) {
            try validate(content)
            return try content.blocks.flatMap { block -> [Item] in
                try Task.checkCancellation()
                switch block {
                case let .text(text):
                    return text.isEmpty ? [] : [.text(text)]
                case let .image(image):
                    guard let prepared = RelayImagePreparer.prepare(image.data, maxBytes: SendDroppedFiles.maxRawBytes) else {
                        throw RoomNotesWire.Failure("A note image could not be prepared for the terminal. The note has been kept.")
                    }
                    return [.text(" "), .image(prepared), .text(" ")]
                }
            }
        }.value
        for item in commands {
            try Task.checkCancellation()
            try await command(item)
        }
    }
}

public extension ViewerRelayClient {
    func pasteRoomNote(_ content: RoomNoteContent, paneID: String, binding: ViewerWorkspaceInputBinding) async throws {
        let epoch = hostConnectionEpoch
        try await RoomNoteTerminalPaste.send(content) { item in
            let response: CommandResponseMessage
            switch item {
            case let .text(text):
                response = try await sendCommand(PasteTerminalText(text: text), paneId: paneID, timeout: 30, inputBinding: binding, expectedHostConnectionEpoch: epoch).get()
            case let .image(image):
                let file = DroppedFile(name: "note-image-\(UUID().uuidString).\(image.format.fileExtension)", data: image.data)
                response = try await sendCommand(SendDroppedFiles(files: [file]), paneId: paneID, timeout: 30, inputBinding: binding, expectedHostConnectionEpoch: epoch).get()
            }
            guard response.success else { throw RoomNotesWire.Failure(response.error ?? "The note could not be pasted.") }
        }
    }
}

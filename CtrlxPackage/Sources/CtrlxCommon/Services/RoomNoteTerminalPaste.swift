import CtrlxNetworking
import Foundation

/// Immutable terminal destination locked when the user initiates "Send to Terminal".
@MainActor
public struct RoomNoteTerminalTarget {
    public let canSendImages: Bool
    public let send: @MainActor (RoomNoteContent) async throws -> Void

    public init(
        canSendImages: Bool = true,
        send: @escaping @MainActor (RoomNoteContent) async throws -> Void
    ) {
        self.canSendImages = canSendImages
        self.send = send
    }
}

/// Captures a locked terminal target for the current Room without ever switching
/// targets silently across async saves, confirmations, or reconnects.
@MainActor
public struct RoomNoteTerminalSender {
    public let canSendImages: @MainActor () -> Bool
    public let lockTarget: @MainActor () -> RoomNoteTerminalTarget?

    public init(
        canSendImages: @escaping @MainActor () -> Bool = { true },
        lockTarget: @escaping @MainActor () -> RoomNoteTerminalTarget?
    ) {
        self.canSendImages = canSendImages
        self.lockTarget = lockTarget
    }

    public var isAvailable: Bool {
        lockTarget() != nil
    }
}

public enum RoomNoteTerminalPaste {
    public enum Item: Equatable, Sendable {
        case text(String)
        case image(ClipboardImage)
    }

    public static func containsNewline(_ content: RoomNoteContent) -> Bool {
        content.blocks.contains { block in
            if case let .text(text) = block {
                return text.contains("\n") || text.contains("\r")
            }
            return false
        }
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

    /// Error thrown before a terminal write command is dispatched, guaranteeing nothing was written for that block.
    public struct PreSendError: LocalizedError, Equatable, Sendable {
        public let message: String

        public init(_ message: String) {
            self.message = message
        }

        public var errorDescription: String? {
            message
        }
    }

    public static func partialSendFailureMessage(underlying: any Error) -> String {
        "Sending stopped partway through (\(underlying.localizedDescription)). Check the terminal before trying again. The note has been kept."
    }

    public static func uncertainSendFailureMessage(underlying: any Error) -> String {
        "Could not confirm whether the note reached the terminal (\(underlying.localizedDescription)). Check the terminal before trying again. The note has been kept."
    }

    /// Prepare every image before sending input, then preserve text/image order
    /// using the same bounded file-drop commands as ordinary image paste.
    /// Stops immediately on the first write failure without retrying.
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
        var sentCount = 0
        for item in commands {
            try Task.checkCancellation()
            do {
                try await command(item)
                sentCount += 1
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as PreSendError {
                if sentCount > 0 {
                    throw RoomNotesWire.Failure(partialSendFailureMessage(underlying: error))
                }
                throw RoomNotesWire.Failure(error.message)
            } catch {
                if sentCount > 0 {
                    throw RoomNotesWire.Failure(partialSendFailureMessage(underlying: error))
                }
                throw RoomNotesWire.Failure(uncertainSendFailureMessage(underlying: error))
            }
        }
    }
}

public extension ViewerRelayClient {
    func pasteRoomNote(
        _ content: RoomNoteContent,
        paneID: String,
        binding: ViewerWorkspaceInputBinding,
        expectedEpoch: UUID? = nil,
        validateTarget: (@MainActor () -> Bool)? = nil
    ) async throws {
        let epoch = expectedEpoch ?? hostConnectionEpoch
        try await RoomNoteTerminalPaste.send(content) { item in
            guard
                isHostConnected,
                hostSupportsTerminalPaste,
                hostConnectionEpoch == epoch,
                workspaceInputState.binding(paneID: paneID) == binding,
                validateTarget?() != false else {
                throw RoomNoteTerminalPaste.PreSendError("The target terminal changed, disconnected, or closed. Try sending again.")
            }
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

    /// Returns a reactive badge from the already-cached Room notes catalog for `roomID`
    /// without issuing any network requests. Returns `nil` when disconnected or uncached.
    func cachedRoomNotesBadge(
        roomID: UUID,
        at now: Date = Date(),
        calendar: Calendar = .current
    ) -> RoomNotesBadge? {
        guard isHostConnected, let summaries = roomNotesCache.peekCatalog(roomID: roomID, revision: roomNotesRevision) else {
            return nil
        }
        return RoomNotesBadge.from(summaries: summaries, at: now, calendar: calendar)
    }
}

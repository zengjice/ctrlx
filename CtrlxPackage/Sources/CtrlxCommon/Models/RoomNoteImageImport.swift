import CtrlxNetworking
import Foundation

/// Prepare a batch before changing the draft; a failed image never inserts a partial batch.
@MainActor
struct RoomNoteImageImport: Identifiable {
    let id = UUID()
    let editorID: UUID
    let sources: [AgentWorkflowImageSource]

    func adding(to content: RoomNoteContent) async throws -> RoomNoteContent {
        var candidate = content
        for source in sources {
            try Task.checkCancellation()
            let prepared = try await source.load()
            let image = RoomNoteImage(data: prepared.data, format: prepared.mediaType == "image/jpeg" ? .jpeg : .png)
            candidate = try await Self.appending(image, to: candidate)
        }
        try Task.checkCancellation()
        return candidate
    }

    @concurrent
    static func appending(_ image: RoomNoteImage, to content: RoomNoteContent) async throws -> RoomNoteContent {
        try Task.checkCancellation()
        var candidate = content
        if case let .text(text)? = candidate.blocks.last {
            if !text.hasSuffix("\n") {
                candidate.blocks[candidate.blocks.count - 1] = .text(text + "\n")
            }
        } else if !candidate.blocks.isEmpty {
            candidate.blocks.append(.text("\n"))
        }
        candidate.blocks.append(.image(image))
        try candidate.validate()
        return candidate
    }
}

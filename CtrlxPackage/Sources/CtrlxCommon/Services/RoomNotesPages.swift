import CtrlxNetworking
import Foundation

@MainActor
enum RoomNotesPages {
    /// Only the versioned, stateless catalog/content endpoints permit parallel reads.
    static func read(checkRevision: Bool, request: @escaping @MainActor @Sendable (Int, UUID?) async throws -> RoomNotesReply) async throws -> (data: Data, revision: UUID) {
        guard case let .chunk(first) = try await request(0, nil) else { throw invalidPage() }
        try validate(first, offset: 0, total: first.total)
        var data = first.data
        while data.count < first.total {
            let offsets = Array(stride(from: data.count, to: first.total, by: RoomNotesWire.chunkBytes).prefix(4))
            let chunks = try await withThrowingTaskGroup(of: RoomNotesChunk.self) { group in
                for offset in offsets {
                    group.addTask {
                        guard case let .chunk(chunk) = try await request(offset, first.revision) else { throw invalidPage() }
                        try validate(chunk, offset: offset, total: first.total)
                        guard !checkRevision || chunk.revision == first.revision else { throw invalidPage() }
                        return chunk
                    }
                }
                var chunks: [RoomNotesChunk] = []
                for try await chunk in group {
                    chunks.append(chunk)
                }
                return chunks.sorted { $0.offset < $1.offset }
            }
            for chunk in chunks {
                data.append(chunk.data)
            }
        }
        try Task.checkCancellation()
        return (data, first.revision)
    }

    private nonisolated static func validate(_ chunk: RoomNotesChunk, offset: Int, total: Int) throws {
        guard
            chunk.offset == offset, chunk.total == total, total > 0,
            offset >= 0, offset < total,
            chunk.data.count == min(RoomNotesWire.chunkBytes, total - offset) else { throw invalidPage() }
    }

    private nonisolated static func invalidPage() -> RoomNotesWire.Failure {
        .init("The Host returned an invalid notes page. Refresh Notes to try again.")
    }
}

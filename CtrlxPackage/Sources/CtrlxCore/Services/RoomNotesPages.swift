import CtrlxNetworking
import Foundation

@MainActor
package enum RoomNotesPages {
    /// Two concurrent 256 KiB chunks saturate the 64 KiB Relay transport window
    /// without monopolizing all four shared file-request slots or risking
    /// wave-tail timeouts on slower links.
    private static let maximumConcurrentChunks = 2

    /// Only the versioned, stateless catalog/content endpoints permit parallel reads.
    package static func read(
        first: RoomNotesChunk? = nil,
        checkRevision: Bool,
        request: @escaping @MainActor @Sendable (Int, UUID?) async throws -> RoomNotesReply
    ) async throws -> (data: Data, revision: UUID) {
        let head: RoomNotesChunk
        if let first {
            head = first
        } else {
            guard case let .chunk(chunk) = try await request(0, nil) else { throw invalidPage() }
            head = chunk
        }
        try validate(head, offset: 0, total: head.total)
        if head.data.count == head.total {
            try Task.checkCancellation()
            return (head.data, head.revision)
        }
        let offsets = Array(stride(from: head.data.count, to: head.total, by: RoomNotesWire.chunkBytes))
        var received: [Int: Data] = [:]
        received.reserveCapacity(offsets.count)
        try await withThrowingTaskGroup(of: RoomNotesChunk.self) { group in
            var nextIndex = 0
            while nextIndex < min(Self.maximumConcurrentChunks, offsets.count) {
                let offset = offsets[nextIndex]
                nextIndex += 1
                group.addTask {
                    guard case let .chunk(chunk) = try await request(offset, head.revision) else { throw invalidPage() }
                    try validate(chunk, offset: offset, total: head.total)
                    guard !checkRevision || chunk.revision == head.revision else { throw invalidPage() }
                    return chunk
                }
            }
            while let chunk = try await group.next() {
                received[chunk.offset] = chunk.data
                if nextIndex < offsets.count {
                    let offset = offsets[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        guard case let .chunk(chunk) = try await request(offset, head.revision) else { throw invalidPage() }
                        try validate(chunk, offset: offset, total: head.total)
                        guard !checkRevision || chunk.revision == head.revision else { throw invalidPage() }
                        return chunk
                    }
                }
            }
        }
        var data = Data()
        data.reserveCapacity(head.total)
        data.append(head.data)
        for offset in offsets {
            guard let part = received[offset] else { throw invalidPage() }
            data.append(part)
        }
        try Task.checkCancellation()
        return (data, head.revision)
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

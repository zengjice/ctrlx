import Foundation
#if os(macOS)
    import Darwin
#endif

/// A verified idle completed reply from a native conversation transcript,
/// used only for explicit operator review when no Stop hook settled the turn.
public struct AgentNativeLatestReply: Equatable, Sendable {
    public let turnID: String
    public let text: String
    public let isFollowUpTurn: Bool

    public init(turnID: String, text: String, isFollowUpTurn: Bool) {
        self.turnID = turnID
        self.text = text
        self.isFollowUpTurn = isFollowUpTurn
    }
}

/// Native status of a saved interim background reply.
public enum AgentNativeBackgroundReplyStatus: Equatable, Sendable {
    /// Native metadata or transcript is unavailable, incomplete, or unverifiable (fail-closed).
    case unknown
    /// Native transcript positively proved the turn identity was reused or invalidated (fail-closed, no fallback).
    case invalidated
    /// Native state positively confirms the target turn still has active background
    /// work or execution in progress (uncorrupted transcript, no later explicit turn,
    /// and no terminal error).
    case active
    /// The saved interim reply still matches the turn's latest completed response.
    case intact
    /// Positive native evidence proves later records superseded or interrupted the interim reply.
    case superseded(interruptedReason: String?)
}

/// Native final-state evidence used alongside the shared transcript revision and
/// live process checks. Success recovery is restricted to ordinary messages.
public protocol AgentNativeReplyVerifying: AgentWorkflowProviding {
    func recoverNativeReply(conversationID: String, nativeTurnID: String, transcriptPath: String) async throws -> AgentWorkflowTranscriptOutcome?
    func latestCompletedReply(conversationID: String, afterNativeTurnID: String, transcriptPath: String) async throws -> AgentNativeLatestReply?
    func backgroundReplyStatus(conversationID: String, nativeTurnID: String, transcriptPath: String, savedReplyText: String) async throws -> AgentNativeBackgroundReplyStatus
    nonisolated func isActiveBackgroundTurnUnchangedSync(conversationID: String, nativeTurnID: String, transcriptPath: String, savedReplyText: String) -> Bool
    /// Checks whether a non-background native turn is still intact after Host restart.
    /// Returns `nil` when native state metadata is not applicable (e.g. non-native transcript path),
    /// `true` when proven live (or cleanly idle when `allowIdle` is true), or `false` when
    /// terminal error, interruption, superseding turn, or unverified fake-busy state is detected.
    func verifyLiveTurnIntact(conversationID: String, nativeTurnID: String, transcriptPath: String, allowIdle: Bool) async throws -> Bool?
    nonisolated func isLiveTurnIntactSync(conversationID: String, nativeTurnID: String, transcriptPath: String, allowIdle: Bool) -> Bool
}

public extension AgentNativeReplyVerifying {
    func latestCompletedReply(conversationID _: String, afterNativeTurnID _: String, transcriptPath _: String) async throws -> AgentNativeLatestReply? {
        nil
    }

    func backgroundReplyStatus(conversationID _: String, nativeTurnID _: String, transcriptPath _: String, savedReplyText _: String) async throws -> AgentNativeBackgroundReplyStatus {
        .unknown
    }

    nonisolated func isActiveBackgroundTurnUnchangedSync(conversationID _: String, nativeTurnID _: String, transcriptPath _: String, savedReplyText _: String) -> Bool {
        true
    }

    func verifyLiveTurnIntact(conversationID _: String, nativeTurnID _: String, transcriptPath _: String, allowIdle _: Bool) async throws -> Bool? {
        nil
    }

    nonisolated func isLiveTurnIntactSync(conversationID _: String, nativeTurnID _: String, transcriptPath _: String, allowIdle _: Bool) -> Bool {
        true
    }
}

#if os(macOS)
    /// Fail-closed, bounded JSONL line reader for native reply inspection.
    /// Rejects symlinks, non-regular or foreign-owned files, truncated trailing
    /// lines without a newline, malformed JSON strings, and concurrent mutations.
    public enum AgentTranscriptLineReader {
        private struct FileRevision: Equatable {
            let device: dev_t
            let inode: ino_t
            let size: UInt64
            let modifiedSeconds: Int
            let modifiedNanoseconds: Int
            let changedSeconds: Int
            let changedNanoseconds: Int

            init(_ info: stat) {
                self.device = info.st_dev
                self.inode = info.st_ino
                self.size = UInt64(info.st_size)
                self.modifiedSeconds = info.st_mtimespec.tv_sec
                self.modifiedNanoseconds = info.st_mtimespec.tv_nsec
                self.changedSeconds = info.st_ctimespec.tv_sec
                self.changedNanoseconds = info.st_ctimespec.tv_nsec
            }
        }

        public static func readStableJSONLines(
            at path: String,
            consume: (Data) throws -> Bool
        ) -> Bool {
            guard !path.isEmpty else { return false }
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }

            var initial = stat()
            guard
                fstat(fd, &initial) == 0,
                initial.st_size > 0,
                initial.st_mode & S_IFMT == S_IFREG,
                initial.st_uid == getuid() else {
                return false
            }
            let expectedRevision = FileRevision(initial)
            let targetSize = expectedRevision.size
            var totalRead: UInt64 = 0
            var endedWithNewline = false
            var record = AgentTranscriptJSONRecord()
            var buffer = [UInt8](repeating: 0, count: 64 * 1_024)

            while totalRead < targetSize {
                let remaining = Int(min(UInt64(buffer.count), targetSize - totalRead))
                let count = buffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    while true {
                        let readBytes = Darwin.read(fd, base, remaining)
                        if readBytes < 0, errno == EINTR {
                            continue
                        }
                        return readBytes
                    }
                }
                guard count > 0 else { return false }
                totalRead += UInt64(count)
                let chunk = Data(buffer[0..<count])
                endedWithNewline = buffer[count - 1] == 10
                var cursor = chunk.startIndex
                while cursor < chunk.endIndex {
                    if let newline = chunk[cursor...].firstIndex(of: 10) {
                        do {
                            if newline > cursor {
                                try record.append(chunk[cursor..<newline])
                            }
                            if !record.retained.isEmpty {
                                guard try consume(record.retained) else { return false }
                                record = AgentTranscriptJSONRecord()
                            }
                        } catch {
                            return false
                        }
                        cursor = chunk.index(after: newline)
                    } else {
                        do {
                            try record.append(chunk[cursor..<chunk.endIndex])
                        } catch {
                            return false
                        }
                        break
                    }
                }
            }

            guard totalRead == targetSize, endedWithNewline, record.retained.isEmpty else {
                return false
            }
            var final = stat()
            guard lstat(path, &final) == 0, final.st_size >= 0, FileRevision(final) == expectedRevision else {
                return false
            }
            return true
        }
    }
#endif

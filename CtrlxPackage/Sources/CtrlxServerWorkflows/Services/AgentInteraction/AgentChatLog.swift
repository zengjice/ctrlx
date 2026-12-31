import CtrlxServerCore
import CryptoKit
import CtrlxPluginProtocol
import Darwin
import Foundation

/// The stamp is a cheap change detector. Reopening a source or crossing a
/// changed stamp additionally checks the bytes on both sides of the index.
package struct ChatLogStamp: Codable, Equatable {
    package let device: dev_t
    package let inode: ino_t
    package let size: Int64
    package let modified: Int
    package let modifiedNS: Int
    package let changed: Int
    package let changedNS: Int

    package init(_ info: stat) throws {
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG else { throw AgentChatSourceError.identity }
        self.device = info.st_dev
        self.inode = info.st_ino
        self.size = info.st_size
        self.modified = info.st_mtimespec.tv_sec
        self.modifiedNS = info.st_mtimespec.tv_nsec
        self.changed = info.st_ctimespec.tv_sec
        self.changedNS = info.st_ctimespec.tv_nsec
    }

    package func permits(_ other: Self) -> Bool {
        self == other || (device == other.device && inode == other.inode && other.size > size)
    }
}

package struct ChatLogCursor: Codable {
    package var stamp: ChatLogStamp
    package var low: Int64
    package var next: Int64
    package var fingerprint = Data()
    package var seeded = false

    package init(_ stamp: ChatLogStamp) {
        self.stamp = stamp
        self.low = stamp.size
        self.next = stamp.size
    }
}

final package class ChatLogFile {
    package let path: String
    package let stamp: ChatLogStamp
    private let fd: Int32
    package private(set) var bytesRead = 0

    /// Foundation normalizes /private/var back to /var on macOS, which
    /// O_NOFOLLOW_ANY and SQLITE_OPEN_NOFOLLOW correctly reject as a link.
    package static func physicalDirectory(_ path: String) throws -> String {
        guard let pointer = realpath(path, nil) else { throw CocoaError(.fileReadNoSuchFile) }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    package init(path: String, root: String) throws {
        guard !path.contains("\0"), root.hasPrefix("/"), path.hasPrefix(root + "/") else { throw AgentChatSourceError.identity }
        let relative = path.dropFirst(root.count)
        guard !relative.split(separator: "/").contains("..") else { throw AgentChatSourceError.identity }
        let base = try Self.physicalDirectory(root)
        guard base == root || URL(fileURLWithPath: root).resolvingSymlinksInPath().path == root else {
            throw AgentChatSourceError.identity
        }
        let resolved = base + relative
        let file = open(resolved, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard file >= 0 else {
            if errno == ENOENT {
                throw CocoaError(.fileReadNoSuchFile)
            }
            throw AgentChatSourceError.identity
        }
        do {
            var info = stat()
            guard fstat(file, &info) == 0 else { throw AgentChatSourceError.identity }
            self.stamp = try ChatLogStamp(info)
            self.path = path
            self.fd = file
        } catch {
            close(file)
            throw error
        }
    }

    deinit { close(fd) }

    package func checkPath() throws {
        var info = stat()
        guard lstat(path, &info) == 0, try stamp.permits(ChatLogStamp(info)) else { throw AgentChatSourceError.identity }
    }

    package func read(_ range: Range<Int64>) throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= stamp.size, range.count <= 4 * 1_024 * 1_024 else {
            throw AgentChatSourceError.identity
        }
        if range.isEmpty {
            return Data()
        }
        var data = Data(count: range.count)
        let count = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, range.lowerBound) }
        guard count == range.count else { throw AgentChatSourceError.identity }
        bytesRead += count
        return data
    }

    package func validateHeader(_ source: AgentChatSource) throws -> Bool {
        guard let validate = source.validateHeader else { return true }
        let limit = min(4 * 1_024 * 1_024, stamp.size)
        var header = Data()
        while header.count < limit {
            let chunk = try read(Int64(header.count)..<min(limit, Int64(header.count + 32 * 1_024)))
            if let end = chunk.firstIndex(of: 10) {
                header.append(chunk[..<end])
                do { try validate(header) } catch { throw AgentChatSourceError.identity }
                return true
            }
            header.append(chunk)
        }
        if limit == stamp.size {
            return false
        }
        throw AgentChatSourceError.identity
    }

    package func fingerprint(_ cursor: ChatLogCursor) throws -> Data {
        var digest = SHA256()
        for offset in Set([Int64(0), cursor.low, cursor.next, cursor.stamp.size]).sorted() {
            try digest.update(data: read(max(0, offset - 512)..<min(cursor.stamp.size, offset + 512)))
        }
        return Data(digest.finalize())
    }

    package func signature(_ range: Range<Int64>) throws -> Data {
        var digest = SHA256()
        try digest.update(data: read(range.prefix(128)))
        if range.count > 128 {
            try digest.update(data: read(range.suffix(128)))
        }
        return Data(digest.finalize().prefix(16))
    }

    package func project(_ range: Range<Int64>, source: AgentChatSource) throws -> AgentChatRecord? {
        if range.count <= ChatLogScanner.block {
            return try source.project(read(range))
        }
        var line = AgentTranscriptJSONRecord(maximumRetainedBytes: 4 * 1_024 * 1_024, retainToolResults: true)
        var start = range.lowerBound
        while start < range.upperBound {
            try Task.checkCancellation()
            let end = min(start + Int64(ChatLogScanner.block), range.upperBound)
            try line.append(read(start..<end))
            start = end
        }
        return try source.project(line.finish())
    }
}

/// Find delimiters independently from parsing. A partial line (including a split
/// UTF-8 sequence) keeps a volatile scan offset but never a committed offset.
final package class ChatLogScanner {
    package static let block = 128 * 1_024
    package struct Line {
        package let range: Range<Int64>
        package let record: AgentChatRecord
    }

    private var tailSearch: Int64?
    private var leftSearch: Int64?
    private var rightSearch: Int64?
    private var large: (range: Range<Int64>, offset: Int64, parser: AgentTranscriptJSONRecord)?
    package private(set) var parsed = 0

    package func hasAppend(_ cursor: ChatLogCursor) -> Bool {
        cursor.seeded && (rightSearch ?? cursor.next) < cursor.stamp.size
    }

    package func scan(
        _ file: ChatLogFile,
        cursor: inout ChatLogCursor,
        source: AgentChatSource,
        backwards: Bool,
        deadline: ContinuousClock.Instant
    ) throws -> [Line] {
        var lines: [Line] = []
        let initialBytes = file.bytesRead
        let width = Int64(Self.block)
        repeat {
            try Task.checkCancellation()
            if !cursor.seeded {
                let end = tailSearch ?? cursor.next
                let start = max(0, end - width)
                let data = try file.read(start..<end)
                if let last = data.lastIndex(of: 10) {
                    cursor.next = start + Int64(last) + 1
                } else if start == 0 {
                    cursor.next = 0
                } else {
                    tailSearch = start
                    continue
                }
                cursor.low = cursor.next
                cursor.seeded = true
                rightSearch = end == cursor.stamp.size ? end : cursor.next
            }

            if let range = large?.range, let offset = large?.offset {
                let end = min(range.upperBound, offset + width)
                do {
                    try large?.parser.append(file.read(offset..<end))
                    large?.offset = end
                    if end < range.upperBound {
                        continue
                    }
                    if let parser = large?.parser {
                        try append(parser.finish(), range: range, source: source, into: &lines)
                    }
                } catch AgentChatSourceError.identity { throw AgentChatSourceError.identity }
                catch {
                    lines.append(.init(range: range, record: .init(barrier: true, truncated: true)))
                }
                large = nil
                if backwards {
                    cursor.low = range.lowerBound
                } else {
                    cursor.next = range.upperBound + 1
                }
                continue
            }

            let start: Int64
            let end: Int64
            if backwards {
                if cursor.low == 0 {
                    break
                }
                end = leftSearch ?? (cursor.low - 1)
                start = max(0, end - width)
            } else {
                start = rightSearch ?? cursor.next
                if start >= file.stamp.size {
                    break
                }
                end = min(start + width, file.stamp.size)
            }
            let block = try file.read(start..<end)
            var delimiters: [Int64] = []
            block.withUnsafeBytes { raw in
                guard var p = raw.baseAddress, let base = raw.baseAddress else { return }
                while let newline = memchr(p, 10, raw.count - (p - base)) {
                    delimiters.append(start + Int64(UnsafeRawPointer(newline) - base))
                    p = UnsafeRawPointer(newline + 1)
                }
            }
            if backwards {
                delimiters.reverse()
                if start == 0 {
                    delimiters.append(-1)
                }
            }
            for delimiter in delimiters {
                let range = backwards ? (delimiter + 1)..<(cursor.low - 1) : cursor.next..<delimiter
                if range.count > Self.block {
                    large = (range, range.lowerBound, .init(maximumRetainedBytes: 4 * 1_024 * 1_024))
                    if backwards {
                        leftSearch = nil
                    } else {
                        rightSearch = nil
                    }
                    break
                }
                if !range.isEmpty {
                    let data = range.lowerBound >= start && range.upperBound <= end
                        ? block[Int(range.lowerBound - start)..<Int(range.upperBound - start)]
                        : try file.read(range)
                    try append(data, range: range, source: source, into: &lines)
                }
                if backwards {
                    cursor.low = delimiter + 1
                    leftSearch = nil
                } else {
                    cursor.next = delimiter + 1
                    rightSearch = nil
                }
                if lines.count >= 256 || ContinuousClock.now >= deadline {
                    return lines
                }
            }
            if large == nil {
                if backwards {
                    leftSearch = start
                } else {
                    rightSearch = end
                }
            }
        } while file.bytesRead - initialBytes < 2 * 1_024 * 1_024 && ContinuousClock.now < deadline
        return lines
    }

    private func append(_ data: Data, range: Range<Int64>, source: AgentChatSource, into lines: inout [Line]) throws {
        parsed += 1
        do {
            if let record = try source.project(data) {
                lines.append(.init(range: range, record: record))
            }
        } catch AgentChatSourceError.identity { throw AgentChatSourceError.identity }
        catch { lines.append(.init(range: range, record: .init(barrier: true, truncated: true))) }
    }
}

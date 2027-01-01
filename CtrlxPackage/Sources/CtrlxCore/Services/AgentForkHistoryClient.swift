import CtrlxNetworking
import Darwin
import Dependencies
import DependenciesMacros
import Foundation

public enum AgentForkHistoryLayout: Sendable, Hashable {
    case codex
    case claude
    case traex

    package var directory: String {
        switch self {
        case .codex: "sessions"
        case .claude: "projects"
        case .traex: "cli/sessions"
        }
    }
}

public struct AgentForkHistoryLocation: Equatable, Sendable {
    public let root: String
    public let filePath: String

    public init(root: String, filePath: String) {
        self.root = root
        self.filePath = filePath
    }
}

@DependencyClient
public struct AgentForkHistoryClient: Sendable {
    public var root: @Sendable (_ sessionID: String, _ roots: [String], _ layout: AgentForkHistoryLayout) async throws -> String
    public var locate: @Sendable (_ sessionID: String, _ roots: [String], _ layout: AgentForkHistoryLayout) async throws -> AgentForkHistoryLocation
}

extension AgentForkHistoryClient: DependencyKey {
    public static let liveValue = liveCached(resolver: .shared)

    package static func liveCached(resolver: AgentForkHistoryResolver = .init()) -> Self {
        Self(
            root: { try await resolver.locate(sessionID: $0, roots: $1, layout: $2).root },
            locate: { try await resolver.locate(sessionID: $0, roots: $1, layout: $2) }
        )
    }
}

/// Incremental directory-mtime index for locating Agent conversation history
/// without re-enumerating unchanged subdirectories on every check.
package actor AgentForkHistoryResolver {
    package static let shared = AgentForkHistoryResolver()

    package struct Metrics: Equatable, Sendable {
        package var directoryReads = 0
        package var directoryCacheHits = 0
    }

    private struct CacheKey: Hashable {
        let storagePath: String
        let layout: AgentForkHistoryLayout
    }

    private enum StampReadResult {
        case success(DirectoryStamp)
        case failure(Int32)
    }

    private struct DirectoryStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        static func read(path: String, followSymlinks: Bool) -> StampReadResult {
            var info = stat()
            let rc = followSymlinks ? stat(path, &info) : lstat(path, &info)
            guard rc == 0 else { return .failure(errno) }
            guard (info.st_mode & S_IFMT) == S_IFDIR else { return .failure(ENOTDIR) }
            return .success(Self(
                device: info.st_dev,
                inode: info.st_ino,
                modifiedSeconds: info.st_mtimespec.tv_sec,
                modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                changedSeconds: info.st_ctimespec.tv_sec,
                changedNanoseconds: info.st_ctimespec.tv_nsec
            ))
        }
    }

    private struct CachedDirectory {
        let stamp: DirectoryStamp
        let subdirectories: [String]
        let candidatesByID: [String: [String]]
    }

    package enum EntryKindProbeResult: Sendable {
        case directory
        case nonDirectory
        case missing
        case error(Int32)
    }

    private static let maxCachedDirectories = 4_096

    private let probeEntryKind: @Sendable (_ path: String, _ reportedType: Int32) -> EntryKindProbeResult
    private var directoryCache: [CacheKey: [String: CachedDirectory]] = [:]
    private var metricsValue = Metrics()

    package init(
        probeEntryKind: @escaping @Sendable (_ path: String, _ reportedType: Int32) -> EntryKindProbeResult = AgentForkHistoryResolver.defaultProbeEntryKind
    ) {
        self.probeEntryKind = probeEntryKind
    }

    package static func defaultProbeEntryKind(path: String, reportedType: Int32) -> EntryKindProbeResult {
        if reportedType == DT_DIR {
            return .directory
        }
        if reportedType != DT_UNKNOWN {
            return .nonDirectory
        }
        var childInfo = stat()
        guard lstat(path, &childInfo) == 0 else {
            let code = errno
            return code == ENOENT ? .missing : .error(code)
        }
        return (childInfo.st_mode & S_IFMT) == S_IFDIR ? .directory : .nonDirectory
    }

    package func metrics() -> Metrics {
        metricsValue
    }

    package func locate(sessionID: String, roots: [String], layout: AgentForkHistoryLayout) throws -> AgentForkHistoryLocation {
        guard let uuid = UUID(uuidString: sessionID) else { throw AgentForkError("The Agent conversation ID is invalid.") }
        let id = uuid.uuidString.lowercased()
        var matchedRoots: Set<String> = []
        var matchedFiles: [String: String] = [:]
        var seenRoots: Set<String> = []
        var canConfirmMissingHistory = true
        for root in roots {
            let trimmedRoot = root.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRoot.isEmpty, trimmedRoot.hasPrefix("/") else { continue }
            let rootURL = URL(fileURLWithPath: trimmedRoot).resolvingSymlinksInPath()
            guard seenRoots.insert(rootURL.path).inserted else { continue }
            let storage = rootURL.appendingPathComponent(layout.directory).resolvingSymlinksInPath()
            guard storage.path.hasPrefix(rootURL.path + "/") else {
                canConfirmMissingHistory = false
                continue
            }
            let candidates = try matchingCandidatePaths(under: storage, layout: layout, id: id)
            for candidatePath in candidates {
                try Task.checkCancellation()
                let resolved = URL(fileURLWithPath: candidatePath).resolvingSymlinksInPath()
                guard
                    resolved.path.hasPrefix(storage.path + "/"),
                    (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                    canConfirmMissingHistory = false
                    continue
                }
                matchedRoots.insert(rootURL.path)
                if let existing = matchedFiles[resolved.path], existing != rootURL.path {
                    throw AgentForkError("The conversation exists in multiple Agent config directories. Resolve the ambiguity before forking.")
                }
                matchedFiles[resolved.path] = rootURL.path
            }
        }
        guard matchedRoots.count == 1, matchedFiles.count == 1, let match = matchedFiles.first else {
            throw AgentForkError(
                matchedFiles.isEmpty
                    ? "The source conversation history is unavailable. Check this Agent's config directory in Host Settings."
                    : "The conversation exists in multiple Agent config files or directories. Resolve the ambiguity before continuing.",
                reason: matchedFiles.isEmpty && canConfirmMissingHistory ? .historyMissing : nil
            )
        }
        return AgentForkHistoryLocation(root: match.value, filePath: match.key)
    }

    private func matchingCandidatePaths(under storage: URL, layout: AgentForkHistoryLayout, id: String) throws -> [String] {
        let cacheKey = CacheKey(storagePath: storage.path, layout: layout)
        switch DirectoryStamp.read(path: storage.path, followSymlinks: true) {
        case .success:
            break
        case let .failure(code) where code == ENOENT:
            directoryCache.removeValue(forKey: cacheKey)
            return []
        case let .failure(code):
            directoryCache.removeValue(forKey: cacheKey)
            throw AgentForkError("The Agent history directory cannot be inspected: \(Self.errnoMessage(code))")
        }

        var cachedTree = directoryCache[cacheKey] ?? [:]
        var queue: [(path: String, isRoot: Bool)] = [(storage.path, true)]
        var queueIndex = 0
        var visitedDirectories: Set<String> = []
        var activeDirectories: Set<String> = []
        var matchedPaths: [String] = []

        while queueIndex < queue.count {
            try Task.checkCancellation()
            let (dirPath, isRoot) = queue[queueIndex]
            queueIndex += 1
            guard visitedDirectories.insert(dirPath).inserted else { continue }

            let beforeStamp: DirectoryStamp
            switch DirectoryStamp.read(path: dirPath, followSymlinks: isRoot) {
            case let .success(stamp):
                beforeStamp = stamp
            case let .failure(code) where code == ENOENT:
                cachedTree.removeValue(forKey: dirPath)
                if isRoot {
                    directoryCache.removeValue(forKey: cacheKey)
                    return []
                }
                continue
            case let .failure(code) where !isRoot && code == ENOTDIR:
                cachedTree.removeValue(forKey: dirPath)
                continue
            case let .failure(code):
                cachedTree.removeValue(forKey: dirPath)
                directoryCache[cacheKey] = cachedTree
                throw AgentForkError("The Agent history directory cannot be inspected: \(Self.errnoMessage(code))")
            }

            if let cached = cachedTree[dirPath], cached.stamp == beforeStamp {
                metricsValue.directoryCacheHits += 1
                activeDirectories.insert(dirPath)
                if let hits = cached.candidatesByID[id] {
                    matchedPaths.append(contentsOf: hits)
                }
                for subdir in cached.subdirectories {
                    queue.append((subdir, false))
                }
                continue
            }

            metricsValue.directoryReads += 1
            guard let dir = opendir(dirPath) else {
                let code = errno
                cachedTree.removeValue(forKey: dirPath)
                if code == ENOENT {
                    if isRoot {
                        directoryCache.removeValue(forKey: cacheKey)
                        return []
                    }
                    continue
                }
                if !isRoot, code == ENOTDIR {
                    continue
                }
                directoryCache[cacheKey] = cachedTree
                throw AgentForkError("The Agent history directory cannot be inspected: \(Self.errnoMessage(code))")
            }
            defer { closedir(dir) }

            var subdirectories: [String] = []
            var candidatesByID: [String: [String]] = [:]
            var entryCount = 0
            var scanComplete = true

            while true {
                if entryCount & 63 == 0 {
                    try Task.checkCancellation()
                }
                entryCount += 1
                errno = 0
                guard let entry = readdir(dir) else {
                    let readErr = errno
                    if readErr != 0 {
                        cachedTree.removeValue(forKey: dirPath)
                        if readErr == ENOENT {
                            scanComplete = false
                            break
                        }
                        directoryCache[cacheKey] = cachedTree
                        throw AgentForkError("The Agent history directory cannot be inspected: \(Self.errnoMessage(readErr))")
                    }
                    break
                }

                let nameLength = Int(entry.pointee.d_namlen)
                guard nameLength > 0 else { continue }
                let (name, extractedID, isHidden): (String, String?, Bool) = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: UInt8.self, capacity: nameLength) { bytesPtr in
                        let buffer = UnsafeBufferPointer(start: bytesPtr, count: nameLength)
                        // Skip ".", "..", and hidden entries (matches `.skipsHiddenFiles`).
                        if buffer[0] == 0x2E {
                            return ("", nil, true)
                        }
                        let idMatch = Self.extractCandidateSessionID(fromNameUTF8: buffer, layout: layout)
                        let fileName = FileManager.default.string(
                            withFileSystemRepresentation: UnsafeRawPointer(bytesPtr).assumingMemoryBound(to: CChar.self),
                            length: nameLength
                        )
                        return (fileName, idMatch, false)
                    }
                }
                guard !isHidden else { continue }

                let fullPath = dirPath == "/" ? "/\(name)" : "\(dirPath)/\(name)"
                let fileType = Int32(entry.pointee.d_type)
                switch probeEntryKind(fullPath, fileType) {
                case .directory:
                    subdirectories.append(fullPath)
                case .nonDirectory:
                    break
                case .missing:
                    scanComplete = false
                case let .error(code):
                    cachedTree.removeValue(forKey: dirPath)
                    directoryCache[cacheKey] = cachedTree
                    throw AgentForkError("The Agent history directory cannot be inspected: \(Self.errnoMessage(code))")
                }
                if let extractedID {
                    candidatesByID[extractedID, default: []].append(fullPath)
                }
            }

            if let hits = candidatesByID[id] {
                matchedPaths.append(contentsOf: hits)
            }
            for subdir in subdirectories {
                queue.append((subdir, false))
            }

            // Only cache a complete directory scan whose stamp remained stable across the full read.
            if scanComplete, case let .success(afterStamp) = DirectoryStamp.read(path: dirPath, followSymlinks: isRoot), afterStamp == beforeStamp {
                cachedTree[dirPath] = CachedDirectory(
                    stamp: beforeStamp,
                    subdirectories: subdirectories,
                    candidatesByID: candidatesByID
                )
                activeDirectories.insert(dirPath)
            } else {
                cachedTree.removeValue(forKey: dirPath)
            }
        }

        cachedTree = cachedTree.filter { activeDirectories.contains($0.key) }
        let otherCachedCount = directoryCache.reduce(0) { $0 + ($1.key == cacheKey ? 0 : $1.value.count) }
        if otherCachedCount + cachedTree.count > Self.maxCachedDirectories {
            directoryCache.removeAll(keepingCapacity: true)
        }
        if cachedTree.count <= Self.maxCachedDirectories {
            directoryCache[cacheKey] = cachedTree
        }
        return matchedPaths
    }

    private static func errnoMessage(_ code: Int32) -> String {
        String(cString: strerror(code))
    }

    /// Extracts a lowercased 36-char UUID from `<uuid>.jsonl` (`.claude`) or
    /// `...-<uuid>.jsonl` (`.codex` / `.traex`) case-insensitively on raw UTF-8 bytes.
    private static func extractCandidateSessionID(
        fromNameUTF8 bytes: UnsafeBufferPointer<UInt8>,
        layout: AgentForkHistoryLayout
    ) -> String? {
        let count = bytes.count
        // ".jsonl" = 6 bytes; canonical UUID = 36 ASCII bytes.
        let requiredLength = layout == .claude ? 42 : 43
        guard count >= requiredLength else { return nil }
        if layout == .claude, count != 42 {
            return nil
        }

        let suffixStart = count - 6
        guard
            bytes[suffixStart] == 0x2E, // '.'
            (bytes[suffixStart + 1] | 0x20) == 0x6A, // 'j'
            (bytes[suffixStart + 2] | 0x20) == 0x73, // 's'
            (bytes[suffixStart + 3] | 0x20) == 0x6F, // 'o'
            (bytes[suffixStart + 4] | 0x20) == 0x6E, // 'n'
            (bytes[suffixStart + 5] | 0x20) == 0x6C // 'l'
        else { return nil }

        let uuidStart = suffixStart - 36
        if layout != .claude, bytes[uuidStart - 1] != 0x2D { // '-'
            return nil
        }

        var lowerUUID = [UInt8](repeating: 0, count: 36)
        for offset in 0..<36 {
            let byte = bytes[uuidStart + offset]
            if offset == 8 || offset == 13 || offset == 18 || offset == 23 {
                guard byte == 0x2D else { return nil }
                lowerUUID[offset] = 0x2D
            } else if byte >= 0x30, byte <= 0x39 {
                lowerUUID[offset] = byte
            } else if byte >= 0x61, byte <= 0x66 {
                lowerUUID[offset] = byte
            } else if byte >= 0x41, byte <= 0x46 {
                lowerUUID[offset] = byte | 0x20
            } else {
                return nil
            }
        }
        return String(bytes: lowerUUID, encoding: .utf8)
    }
}

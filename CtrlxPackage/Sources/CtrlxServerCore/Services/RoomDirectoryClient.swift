import CtrlxCore
import CtrlxNetworking
import Darwin
import Darwin.membership
import Dependencies
import DependenciesMacros
import Foundation
import os

@DependencyClient
package struct RoomDirectoryClient: Sendable {
    package struct FolderIdentity: Codable, Equatable, Hashable, Sendable {
        package let device: dev_t
        package let inode: ino_t
    }

    package var resolve: @Sendable (_ path: String) async throws -> String
    package var folderTrustIdentity: @Sendable (_ path: String) async -> FolderIdentity?
    package var list: @Sendable (_ request: ListRoomDirectories) async throws -> RoomDirectoryListing
    package var create: @Sendable (_ request: CreateRoomDirectory) async throws -> String
}

extension RoomDirectoryClient: DependencyKey {
    package static let liveValue = Self(
        // RoomDirectoryResolver is stateless; fresh instances avoid serializing
        // trust/path checks, while directory scans run on a bounded non-cooperative
        // coordinator so hung mounts cannot pin Swift Concurrency threads.
        resolve: { try await RoomDirectoryResolver().resolve($0) },
        folderTrustIdentity: { await RoomDirectoryResolver().folderTrustIdentity($0) },
        list: { try await RoomDirectoryScanCoordinator.shared.list($0) },
        create: { try await RoomDirectoryResolver().create($0) }
    )
}

/// Isolates blocking POSIX directory scans off the Swift Concurrency cooperative
/// thread pool, coalesces duplicate in-flight scans for the same query, and caps
/// total concurrent workers so broken mounts cannot starve the Host.
final package class RoomDirectoryScanCoordinator: Sendable {
    package typealias Scanner = @Sendable (ListRoomDirectories, @escaping @Sendable () -> Bool) throws -> RoomDirectoryListing

    package static let shared = RoomDirectoryScanCoordinator()
    package static let defaultMaximumConcurrentScans = 6

    private struct ScanKey: Hashable {
        package let path: String
        package let includeHidden: Bool
    }

    private struct Waiter {
        package let id: UUID
        package let continuation: CheckedContinuation<RoomDirectoryListing, any Error>
    }

    private struct InFlightScan {
        package let workerID: UUID
        package let request: ListRoomDirectories
        package var waiters: [Waiter]
    }

    private struct State {
        package var inFlight: [ScanKey: InFlightScan] = [:]
        package var activeWorkers = 0
    }

    private let maximumConcurrentScans: Int
    private let scanner: Scanner
    private let state = OSAllocatedUnfairLock(initialState: State())

    package init(
        maximumConcurrentScans: Int = RoomDirectoryScanCoordinator.defaultMaximumConcurrentScans,
        scanner: @escaping Scanner = { request, isCancelled in
            try RoomDirectoryResolver.scan(request, isCancelled: isCancelled)
        }
    ) {
        self.maximumConcurrentScans = max(1, maximumConcurrentScans)
        self.scanner = scanner
    }

    package var activeWorkerCount: Int {
        state.withLock(\.activeWorkers)
    }

    package func list(_ request: ListRoomDirectories) async throws -> RoomDirectoryListing {
        try Task.checkCancellation()
        let key = ScanKey(path: request.path, includeHidden: request.includeHidden)
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enum Action {
                    case attached
                    case launch(UUID)
                    case cancelled
                    case busy
                }
                let action: Action = state.withLock { state in
                    if Task.isCancelled {
                        return .cancelled
                    }
                    if var existing = state.inFlight[key] {
                        existing.waiters.append(.init(id: waiterID, continuation: continuation))
                        state.inFlight[key] = existing
                        return .attached
                    }
                    guard state.activeWorkers < maximumConcurrentScans else {
                        return .busy
                    }
                    let workerID = UUID()
                    state.activeWorkers += 1
                    state.inFlight[key] = InFlightScan(
                        workerID: workerID,
                        request: request,
                        waiters: [.init(id: waiterID, continuation: continuation)]
                    )
                    return .launch(workerID)
                }
                switch action {
                case .attached:
                    break
                case let .launch(workerID):
                    spawnWorker(workerID: workerID, key: key, request: request)
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                case .busy:
                    continuation.resume(throwing: RoomDirectoryResolver.DirectoryError.tooManyScans)
                }
            }
        } onCancel: {
            cancelWaiter(id: waiterID, key: key)
        }
    }

    private func spawnWorker(workerID: UUID, key: ScanKey, request: ListRoomDirectories) {
        let isCancelled: @Sendable () -> Bool = { [weak self] in
            guard let self else { return true }
            return self.state.withLock { state in
                guard let current = state.inFlight[key], current.workerID == workerID else {
                    return true
                }
                return current.waiters.isEmpty
            }
        }
        Thread.detachNewThread { [weak self, scanner] in
            guard let self else { return }
            let result: Result<RoomDirectoryListing, any Error> = if isCancelled() {
                .failure(CancellationError())
            } else {
                Result { try scanner(request, isCancelled) }
            }
            self.finishWorker(workerID: workerID, key: key, result: result)
        }
    }

    private func cancelWaiter(id: UUID, key: ScanKey) {
        let removed: Waiter? = state.withLock { state in
            guard
                var current = state.inFlight[key],
                let index = current.waiters.firstIndex(where: { $0.id == id })
            else { return nil }
            let waiter = current.waiters.remove(at: index)
            state.inFlight[key] = current
            return waiter
        }
        removed?.continuation.resume(throwing: CancellationError())
    }

    private func finishWorker(workerID: UUID, key: ScanKey, result: Result<RoomDirectoryListing, any Error>) {
        enum Action {
            case complete([Waiter], Result<RoomDirectoryListing, any Error>)
            case relaunch(UUID, ListRoomDirectories)
            case none
        }
        let action: Action = state.withLock { state in
            state.activeWorkers = max(0, state.activeWorkers - 1)
            guard let current = state.inFlight[key], current.workerID == workerID else {
                return .none
            }
            if case let .failure(error) = result, error is CancellationError, !current.waiters.isEmpty {
                let nextWorkerID = UUID()
                state.activeWorkers += 1
                state.inFlight[key] = InFlightScan(
                    workerID: nextWorkerID,
                    request: current.request,
                    waiters: current.waiters
                )
                return .relaunch(nextWorkerID, current.request)
            }
            state.inFlight.removeValue(forKey: key)
            return .complete(current.waiters, result)
        }
        switch action {
        case let .complete(waiters, result):
            for waiter in waiters {
                waiter.continuation.resume(with: result)
            }
        case let .relaunch(nextWorkerID, request):
            spawnWorker(workerID: nextWorkerID, key: key, request: request)
        case .none:
            break
        }
    }
}

/// Filesystem checks run on the Host, off the UI actor, before creating tmux state.
package actor RoomDirectoryResolver {
    package static let shared = RoomDirectoryResolver()
    package static let maximumResults = 200
    package static let maximumEntryBytes = 128 * 1_024
    private static let scanObserverLock = OSAllocatedUnfairLock<(@Sendable (ListRoomDirectories) -> Void)?>(initialState: nil)

    package static func setScanObserverForTesting(_ observer: (@Sendable (ListRoomDirectories) -> Void)?) {
        scanObserverLock.withLock { $0 = observer }
    }

    /// A persistent trust decision must not follow a replacement, a shared writable folder,
    /// or the user's home directory itself (under any path alias).
    package func folderTrustIdentity(_ path: String) -> RoomDirectoryClient.FolderIdentity? {
        Self.verifyFolderTrustIdentity(path)
    }

    /// Synchronous POSIX check usable both off-main-actor and inside the synchronous
    /// `gate.perform(claim)` launch boundary to close TOCTOU directory changes before send.
    package nonisolated static func verifyFolderTrustIdentity(_ path: String) -> RoomDirectoryClient.FolderIdentity? {
        guard path.hasPrefix("/"), path != "/", !path.utf8.contains(0) else { return nil }
        let directory = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        var info = stat()
        guard
            fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
            Self.onlyOwnerCanModify(directory, owner: info.st_uid) else { return nil }
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        var homeInfo = stat()
        guard stat(homePath, &homeInfo) == 0, homeInfo.st_mode & S_IFMT == S_IFDIR else { return nil }
        guard info.st_dev != homeInfo.st_dev || info.st_ino != homeInfo.st_ino else { return nil }
        return .init(device: info.st_dev, inode: info.st_ino)
    }

    package nonisolated static func onlyOwnerCanModify(_ descriptor: Int32, owner: uid_t) -> Bool {
        // Darwin returns ENOENT for an open file with no extended ACL.
        guard let acl = acl_get_fd(descriptor) else { return errno == ENOENT }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let readOnly = [ACL_LIST_DIRECTORY, ACL_SEARCH, ACL_READ_ATTRIBUTES, ACL_READ_EXTATTRIBUTES, ACL_READ_SECURITY, ACL_SYNCHRONIZE]
            .reduce(acl_permset_mask_t(0)) { $0 | acl_permset_mask_t($1.rawValue) }
        var position = ACL_FIRST_ENTRY
        var entry: acl_entry_t?
        while acl_get_entry(acl, position.rawValue, &entry) == 0 {
            position = ACL_NEXT_ENTRY
            var tag = ACL_UNDEFINED_TAG
            var mask: acl_permset_mask_t = 0
            guard let entry, acl_get_tag_type(entry, &tag) == 0 else { return false }
            if tag == ACL_EXTENDED_DENY {
                continue
            }
            guard tag == ACL_EXTENDED_ALLOW, acl_get_permset_mask_np(entry, &mask) == 0 else { return false }
            if mask & ~readOnly == 0 {
                continue
            }
            guard let principal = acl_get_qualifier(entry) else { return false }
            defer { acl_free(principal) }
            var id: id_t = 0
            var type: Int32 = 0
            guard
                mbr_uuid_to_id(principal.assumingMemoryBound(to: UInt8.self), &id, &type) == 0,
                type == ID_TYPE_UID, id == owner else { return false }
        }
        // ACL_NEXT_ENTRY reports EINVAL after the last valid entry.
        return position == ACL_NEXT_ENTRY && errno == EINVAL
    }

    package func create(_ request: CreateRoomDirectory) throws -> String {
        try Task.checkCancellation()
        guard RoomDirectoryName.isValid(request.name) else { throw DirectoryError.invalidName }
        guard request.parentDirectory.utf8.count <= 4_096 else { throw DirectoryError.invalidPath }
        let parent = try resolve(request.parentDirectory)
        let directory = (parent as NSString).appendingPathComponent(request.name)
        // mkdir is exclusive: an existing directory, file or symlink must fail.
        // No shell, intermediate parents, or overwriting an existing item.
        guard mkdir(directory, 0o777) == 0 else {
            let code = errno
            if code == EEXIST {
                throw DirectoryError.alreadyExists(request.name)
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: directory])
        }
        return directory
    }

    package static func respond(to command: CommandMessage, request: CreateRoomDirectory) async -> CommandResponseMessage {
        @Dependency(RoomDirectoryClient.self) var client
        do {
            let directory = try await client.create(request)
            return CommandResponseMessage(commandId: command.id, success: true, createdDirectory: directory)
        } catch {
            return .failure(for: command.id, error: error.localizedDescription)
        }
    }

    package func list(_ request: ListRoomDirectories) throws -> RoomDirectoryListing {
        try Self.scan(request, isCancelled: { Task.isCancelled })
    }

    package nonisolated static func scan(
        _ request: ListRoomDirectories,
        isCancelled: () -> Bool = { false }
    ) throws -> RoomDirectoryListing {
        if isCancelled() {
            throw CancellationError()
        }
        if let observer = scanObserverLock.withLock({ $0 }) {
            observer(request)
            if isCancelled() {
                throw CancellationError()
            }
        }
        let files = FileManager.default
        guard
            request.path.utf8.count <= 4_096,
            let path = RoomDirectoryPath.expanded(request.path, hostHome: files.homeDirectoryForCurrentUser.path)
        else { throw DirectoryError.invalidPath }

        var isDirectory: ObjCBool = false
        let exists = files.fileExists(atPath: path, isDirectory: &isDirectory)
        let exact = exists && isDirectory.boolValue
        let directory: String
        let prefix: String
        if exact {
            guard files.isReadableFile(atPath: path), files.isExecutableFile(atPath: path) else {
                throw DirectoryError.inaccessible(path)
            }
            directory = path
            prefix = ""
        } else {
            // A slash means the user explicitly chose a directory; do not
            // silently fall back to a parent when it vanishes or is a file.
            guard !exists, !request.path.hasSuffix("/") else { throw DirectoryError.notDirectory(path) }
            directory = try Self.resolvePath((path as NSString).deletingLastPathComponent)
            prefix = (path as NSString).lastPathComponent
        }

        guard let handle = opendir(directory) else { throw DirectoryError.inaccessible(directory) }
        defer { closedir(handle) }
        let descriptor = dirfd(handle)
        let includeHidden = request.includeHidden || prefix.hasPrefix(".")
        let directoryPrefix = directory.hasSuffix("/") ? directory : directory + "/"
        var entries: [RoomDirectoryEntry] = []
        var scannedCount = 0
        while true {
            if scannedCount & 63 == 0, isCancelled() {
                throw CancellationError()
            }
            scannedCount += 1
            errno = 0
            guard let entry = readdir(handle) else {
                guard errno == 0 else { throw DirectoryError.inaccessible(directory) }
                break
            }
            let entryType = entry.pointee.d_type
            // Filter out known non-directories and dot entries before allocating
            // Swift Strings or building paths so file-heavy directories stay fast.
            guard entryType == UInt8(DT_DIR) || entryType == UInt8(DT_LNK) || entryType == UInt8(DT_UNKNOWN) else {
                continue
            }
            let nameLength = Int(entry.pointee.d_namlen)
            guard nameLength > 0 else { continue }
            if entry.pointee.d_name.0 == 0x2E {
                if !includeHidden || nameLength == 1 || (nameLength == 2 && entry.pointee.d_name.1 == 0x2E) {
                    continue
                }
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: nameLength + 1) {
                    String(cString: $0)
                }
            }
            guard
                prefix.isEmpty || name.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil,
                !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                Self.isDirectoryEntry(type: entryType, name: name, descriptor: descriptor)
            else { continue }
            entries.append(.init(name: name, path: directoryPrefix + name))
        }
        if isCancelled() {
            throw CancellationError()
        }
        let totalMatches = entries.count
        let topMatches = Self.topSortedEntries(entries, limit: Self.maximumResults)
        // Bound bytes as well as count: deeply nested paths and JSON escaping
        // must still fit the encrypted Relay frame without any server changes.
        let encoder = JSONEncoder()
        var bounded: [RoomDirectoryEntry] = []
        var byteCount = 0
        for entry in topMatches {
            let size = try encoder.encode(entry).count + 1
            guard byteCount + size <= Self.maximumEntryBytes else { break }
            bounded.append(entry)
            byteCount += size
        }
        return RoomDirectoryListing(
            directory: directory,
            parentDirectory: exact ? (directory == "/" ? nil : (directory as NSString).deletingLastPathComponent) : directory,
            isExactDirectory: exact,
            entries: bounded,
            isTruncated: totalMatches > bounded.count
        )
    }

    private static func entryPrecedes(_ lhs: RoomDirectoryEntry, _ rhs: RoomDirectoryEntry) -> Bool {
        let order = lhs.name.localizedStandardCompare(rhs.name)
        if order == .orderedSame {
            return lhs.name < rhs.name
        }
        return order == .orderedAscending
    }

    /// Selects the smallest `limit` entries in `localizedStandardCompare` order
    /// without paying O(N log N) ICU comparisons on huge directories.
    private static func topSortedEntries(_ entries: [RoomDirectoryEntry], limit: Int) -> [RoomDirectoryEntry] {
        guard limit > 0, !entries.isEmpty else { return [] }
        if entries.count <= limit {
            return entries.sorted(by: entryPrecedes)
        }
        // Max-heap of size `limit`: heap[0] is the largest of the `limit` smallest seen so far.
        var heap = Array(entries.prefix(limit))
        func siftDown(_ start: Int) {
            var index = start
            while true {
                let left = index * 2 + 1
                guard left < heap.count else { return }
                let right = left + 1
                var largest = index
                if entryPrecedes(heap[largest], heap[left]) {
                    largest = left
                }
                if right < heap.count, entryPrecedes(heap[largest], heap[right]) {
                    largest = right
                }
                guard largest != index else { return }
                heap.swapAt(index, largest)
                index = largest
            }
        }
        for i in stride(from: heap.count / 2 - 1, through: 0, by: -1) {
            siftDown(i)
        }
        for candidate in entries.dropFirst(limit) where entryPrecedes(candidate, heap[0]) {
            heap[0] = candidate
            siftDown(0)
        }
        return heap.sorted(by: entryPrecedes)
    }

    package static func isDirectoryEntry(type: UInt8, name: String, descriptor: Int32) -> Bool {
        // Statting a mount point can wait indefinitely for a broken NFS server.
        // readdir already provides the type; inspect only links/unknown entries.
        if type == UInt8(DT_DIR) {
            return true
        }
        guard type == UInt8(DT_LNK) || type == UInt8(DT_UNKNOWN) else { return false }
        var value = stat()
        return fstatat(descriptor, name, &value, 0) == 0 && value.st_mode & S_IFMT == S_IFDIR
    }

    /// Shared command handler, kept independent of tmux so browsing cannot
    /// accidentally create panes or invoke an agent.
    package static func respond(to command: CommandMessage, request: ListRoomDirectories) async -> CommandResponseMessage {
        @Dependency(RoomDirectoryClient.self) var client
        do {
            let listing = try await client.list(request)
            return CommandResponseMessage(commandId: command.id, success: true, directoryListing: listing)
        } catch {
            return .failure(for: command.id, error: error.localizedDescription)
        }
    }

    package func resolve(_ input: String) throws -> String {
        try Self.resolvePath(input)
    }

    package nonisolated static func resolvePath(_ input: String) throws -> String {
        let files = FileManager.default
        guard let path = RoomDirectoryPath.expanded(input, hostHome: files.homeDirectoryForCurrentUser.path) else {
            throw DirectoryError.invalidPath
        }
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw DirectoryError.notDirectory(path)
        }
        guard files.isReadableFile(atPath: path), files.isExecutableFile(atPath: path) else {
            throw DirectoryError.inaccessible(path)
        }
        return path
    }

    package enum DirectoryError: Error, LocalizedError, Equatable {
        case invalidPath
        case invalidName
        case alreadyExists(String)
        case notDirectory(String)
        case inaccessible(String)
        case tooManyScans

        package var errorDescription: String? {
            switch self {
            case .invalidPath: "Enter an absolute Host directory or ~/… without control characters."
            case .invalidName: "Enter one folder name, without / or control characters."
            case let .alreadyExists(name): "An item named \(name) already exists in this directory."
            case let .notDirectory(path): "Directory does not exist on the Host: \(path)"
            case let .inaccessible(path): "Directory is not accessible on the Host: \(path)"
            case .tooManyScans: "Too many directory scans are already in progress. Please try again."
            }
        }
    }
}

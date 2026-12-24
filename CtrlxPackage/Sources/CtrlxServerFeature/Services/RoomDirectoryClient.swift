import CtrlxCommon
import CtrlxNetworking
import Darwin
import Darwin.membership
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
struct RoomDirectoryClient: Sendable {
    struct FolderIdentity: Codable, Equatable, Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    var resolve: @Sendable (_ path: String) async throws -> String
    var folderTrustIdentity: @Sendable (_ path: String) async -> FolderIdentity?
    var list: @Sendable (_ request: ListRoomDirectories) async throws -> RoomDirectoryListing
    var create: @Sendable (_ request: CreateRoomDirectory) async throws -> String
}

extension RoomDirectoryClient: DependencyKey {
    static let liveValue = Self(
        resolve: { try await RoomDirectoryResolver.shared.resolve($0) },
        folderTrustIdentity: { await RoomDirectoryResolver.shared.folderTrustIdentity($0) },
        list: { try await RoomDirectoryResolver.shared.list($0) },
        create: { try await RoomDirectoryResolver.shared.create($0) }
    )
}

/// Filesystem checks run on the Host, off the UI actor, before creating tmux state.
actor RoomDirectoryResolver {
    static let shared = RoomDirectoryResolver()
    static let maximumResults = 200
    static let maximumEntryBytes = 128 * 1_024

    /// A persistent trust decision must not follow a replacement, a shared writable folder,
    /// or the user's home directory itself (under any path alias).
    func folderTrustIdentity(_ path: String) -> RoomDirectoryClient.FolderIdentity? {
        Self.verifyFolderTrustIdentity(path)
    }

    /// Synchronous POSIX check usable both off-main-actor and inside the synchronous
    /// `gate.perform(claim)` launch boundary to close TOCTOU directory changes before send.
    nonisolated static func verifyFolderTrustIdentity(_ path: String) -> RoomDirectoryClient.FolderIdentity? {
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

    nonisolated static func onlyOwnerCanModify(_ descriptor: Int32, owner: uid_t) -> Bool {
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

    func create(_ request: CreateRoomDirectory) throws -> String {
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

    static func respond(to command: CommandMessage, request: CreateRoomDirectory) async -> CommandResponseMessage {
        @Dependency(RoomDirectoryClient.self) var client
        do {
            let directory = try await client.create(request)
            return CommandResponseMessage(commandId: command.id, success: true, createdDirectory: directory)
        } catch {
            return .failure(for: command.id, error: error.localizedDescription)
        }
    }

    func list(_ request: ListRoomDirectories) throws -> RoomDirectoryListing {
        try Task.checkCancellation()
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
            directory = try resolve(path)
            prefix = ""
        } else {
            // A slash means the user explicitly chose a directory; do not
            // silently fall back to a parent when it vanishes or is a file.
            guard !exists, !request.path.hasSuffix("/") else { throw DirectoryError.notDirectory(path) }
            directory = try resolve((path as NSString).deletingLastPathComponent)
            prefix = (path as NSString).lastPathComponent
        }

        guard let handle = opendir(directory) else { throw DirectoryError.inaccessible(directory) }
        defer { closedir(handle) }
        let descriptor = dirfd(handle)
        let includeHidden = request.includeHidden || prefix.hasPrefix(".")
        var entries: [RoomDirectoryEntry] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(handle) else {
                guard errno == 0 else { throw DirectoryError.inaccessible(directory) }
                break
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            let childPath = (directory as NSString).appendingPathComponent(name)
            guard
                name != ".", name != "..", includeHidden || !name.hasPrefix("."),
                prefix.isEmpty || name.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil,
                RoomDirectoryPath.isValid(childPath),
                Self.isDirectoryEntry(type: entry.pointee.d_type, name: name, descriptor: descriptor)
            else { continue }
            entries.append(.init(name: name, path: childPath))
        }
        entries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        // Bound bytes as well as count: deeply nested paths and JSON escaping
        // must still fit the encrypted Relay frame without any server changes.
        let encoder = JSONEncoder()
        var bounded: [RoomDirectoryEntry] = []
        var byteCount = 0
        for entry in entries.prefix(Self.maximumResults) {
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
            isTruncated: entries.count > bounded.count
        )
    }

    static func isDirectoryEntry(type: UInt8, name: String, descriptor: Int32) -> Bool {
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
    static func respond(to command: CommandMessage, request: ListRoomDirectories) async -> CommandResponseMessage {
        @Dependency(RoomDirectoryClient.self) var client
        do {
            let listing = try await client.list(request)
            return CommandResponseMessage(commandId: command.id, success: true, directoryListing: listing)
        } catch {
            return .failure(for: command.id, error: error.localizedDescription)
        }
    }

    func resolve(_ input: String) throws -> String {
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

    enum DirectoryError: Error, LocalizedError, Equatable {
        case invalidPath
        case invalidName
        case alreadyExists(String)
        case notDirectory(String)
        case inaccessible(String)

        var errorDescription: String? {
            switch self {
            case .invalidPath: "Enter an absolute Host directory or ~/… without control characters."
            case .invalidName: "Enter one folder name, without / or control characters."
            case let .alreadyExists(name): "An item named \(name) already exists in this directory."
            case let .notDirectory(path): "Directory does not exist on the Host: \(path)"
            case let .inaccessible(path): "Directory is not accessible on the Host: \(path)"
            }
        }
    }
}

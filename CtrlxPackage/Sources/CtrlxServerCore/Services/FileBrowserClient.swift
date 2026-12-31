import CtrlxCore
import CtrlxNetworking
import Darwin
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
package struct FileBrowserClient: Sendable {
    package var request: @Sendable (FileBrowserOperation) async throws -> FileBrowserResponse
    package var download: @Sendable (_ path: String, _ offset: Int, _ revision: String, _ maxChunkBytes: Int?) async throws -> FileBrowserResponse
    package var repositoryFile: @Sendable (_ path: String, _ projectDirectory: String) async throws -> FileBrowserEntry
    package var localFileURL: @Sendable (FileBrowserEntry) async throws -> URL
    package var localPreview: @Sendable (FileBrowserEntry) async throws -> Data
}

extension FileBrowserClient: DependencyKey {
    package static let liveValue = Self(
        request: {
            if case let .upload(operation) = $0 {
                return try await HostFileUploads.local.request(operation)
            }
            return try await HostFileBrowser.shared.request($0)
        },
        download: {
            try await HostFileBrowser.shared.request(
                .download(path: $0, offset: $1, revision: $2),
                maxDownloadChunkBytes: $3
            )
        },
        repositoryFile: { try await HostFileBrowser.shared.repositoryFile(path: $0, projectDirectory: $1) },
        localFileURL: { try await HostFileBrowser.shared.localFileURL($0) },
        localPreview: { try await HostFileBrowser.shared.localPreview($0) }
    )
}

extension FileBrowserSource {
    package static func local(
        paneID: String?,
        tmux: TmuxService,
        windows: MirrorWindowManager,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        onUserInteraction: (@MainActor (FileBrowserOperation) -> Void)? = nil
    ) -> Self {
        let identity = expectedWorkspacePane ?? paneID.flatMap { windows.paneStates[$0]?.workspaceIdentity }
        return Self(id: "local", paneID: paneID, createDirectory: { request in
            @Dependency(RoomDirectoryClient.self) var client
            return try await client.create(request)
        }, localFileURL: { info in
            @Dependency(FileBrowserClient.self) var client
            return try await client.localFileURL(info)
        }, localPreview: { info in
            @Dependency(FileBrowserClient.self) var client
            return try await client.localPreview(info)
        }, downloadChunkBytes: FileBrowserLimits.largeDownloadChunkBytes, downloadChunk: { path, offset, revision, maxBytes in
            try Task.checkCancellation()
            @Dependency(FileBrowserClient.self) var client
            let response = try await client.download(path, offset, revision, maxBytes)
            onUserInteraction?(.download(path: path, offset: offset, revision: revision))
            return response
        }) { operation in
            @Dependency(FileBrowserClient.self) var client

            @MainActor
            func validateSource() throws {
                try Task.checkCancellation()
                guard operation.usesSourcePane else { return }
                let pane = paneID.flatMap { windows.paneStates[$0] }
                guard identity?.isSamePane(as: pane?.workspaceIdentity) ?? (pane?.workspaceIdentity == nil) else {
                    throw FileBrowserError.message("The source terminal changed. Select the restored terminal and try again.")
                }
                if case let .repositoryInfo(_, context) = operation {
                    guard let pane, RepositoryFileContext(pane: pane) == context else {
                        throw FileBrowserError.message("The source Agent's workspace changed. Open a link from the current session.")
                    }
                }
            }

            @MainActor
            func sourceDirectory() async throws -> String? {
                guard let paneID, paneID.first == "%", UInt64(paneID.dropFirst()) != nil else { return nil }
                let read = ["display-message", "-p", "-t", paneID, "#{pane_current_path}"]
                let arguments = try identity.map { try WorkspaceTerminalInputGuard.arguments(target: paneID, identity: $0, commands: [read]) } ?? read
                let result = try await tmux.runTmuxCommand(arguments)
                try validateSource()
                if identity != nil {
                    guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
                    try WorkspaceTerminalInputGuard.validate(output: result.stdoutString)
                }
                return result.isSuccess ? result.stdoutString.trimmingCharacters(in: .newlines) : nil
            }

            try validateSource()
            let response: FileBrowserResponse
            if case let .repositoryInfo(path, context) = operation {
                response = try await .info(client.repositoryFile(path, context.projectDirectory))
            } else if case let .repositoryFile(path, projectDirectory) = operation {
                response = try await .info(client.repositoryFile(path, projectDirectory))
            } else {
                var request = operation
                if case let .list(nil, offset, hidden) = operation {
                    // Resolve only at open/explicit follow. A later cd must not move an
                    // already open browser, and each split must use its own pane ID.
                    var candidates: [String] = []
                    if let paneID, let path = windows.paneStates[paneID]?.agentSession?.detectedProjectPath {
                        candidates.append(path)
                    }
                    if let path = try await sourceDirectory() {
                        candidates.append(path)
                    }
                    candidates.append("~/")
                    @Dependency(RoomDirectoryClient.self) var directories
                    var directory: String?
                    for candidate in candidates {
                        do { directory = try await directories.resolve(candidate)
                            break
                        } catch is CancellationError { throw CancellationError() }
                        catch { continue } // A deleted cwd falls back to Home.
                    }
                    guard let directory else { throw FileBrowserError.message("The Host home directory is unavailable.") }
                    try validateSource()
                    request = .list(path: directory, offset: offset, includeHidden: hidden)
                }
                response = try await client.request(request)
            }
            try validateSource()
            if operation.usesSourcePane, identity != nil {
                // The published pane cache can lag behind a tmux restart. Check the
                // actual server again before returning a source-derived result.
                _ = try await sourceDirectory()
                try Task.checkCancellation()
            }
            onUserInteraction?(operation)
            return response
        }
    }
}

/// Separate from tmux and UI actors: browsing cannot block a terminal input queue.
package actor HostFileBrowser {
    package static let shared = HostFileBrowser()
    private let files = FileManager.default
    // Two bounded previews (at most 16 MiB total) survive tab switches. Every
    // hit still validates the live file; viewers never use this cache.
    private var previews: [(info: FileBrowserEntry, data: Data)] = []
    private var directoryPageSnapshot: (path: String, hidden: Bool, revision: String, entries: [FileBrowserEntry])?

    package func request(_ request: FileBrowserOperation, maxDownloadChunkBytes: Int? = nil) async throws -> FileBrowserResponse {
        try Task.checkCancellation()
        switch request {
        case .tabs:
            throw FileBrowserError.message("Files tabs require the Host workspace registry.")
        case .upload:
            throw FileBrowserError.message("Uploads require a connection-owned writer.")
        case .repositoryInfo:
            throw FileBrowserError.message("Repository links require a current source Agent.")
        case let .repositoryFile(path, projectDirectory):
            return try await .info(repositoryFile(path: path, projectDirectory: projectDirectory))
        case let .list(path, offset, hidden):
            return try .listing(list(path: path ?? "~/", offset: offset, hidden: hidden))
        case let .info(path):
            return try await .info(previewInfo(path: path))
        case let .read(path, offset, revision):
            let path = try resolve(path)
            let data = try read(path: path, offset: offset, revision: revision)
            return .chunk(.init(path: path, revision: revision, offset: offset, data: data))
        case let .download(path, offset, revision):
            let path = try resolve(path)
            let data = try read(
                path: path,
                offset: offset,
                revision: revision,
                download: true,
                maxChunkBytes: maxDownloadChunkBytes
            )
            return .chunk(.init(path: path, revision: revision, offset: offset, data: data))
        case let .saveMarkdown(path, revision, data):
            let saved = try saveMarkdown(path: resolve(path), revision: revision, data: data)
            return try await .info(previewInfo(path: saved.path))
        case let .search(path, query, mode, hidden):
            return try .search(search(path: resolve(path), query: query, mode: mode, hidden: hidden))
        }
    }

    package func repositoryFile(path: String, projectDirectory: String) async throws -> FileBrowserEntry {
        guard RepositoryFileLink.isValid(path: path), projectDirectory.hasPrefix("/") else {
            throw FileBrowserError.message("Invalid workspace-relative path.")
        }
        let root = try await workspaceRoot(projectDirectory: projectDirectory)
        return try workspaceEntry(path: path, root: root)
    }

    private func previewInfo(path: String) async throws -> FileBrowserEntry {
        let info = try entry(path: resolve(path))
        // A failed root lookup must not prevent reading the document itself.
        let root = info.kind == .markdown ? try? await workspaceRoot(projectDirectory: (info.path as NSString).deletingLastPathComponent) : nil
        return .init(
            path: info.path,
            name: info.name,
            kind: info.kind,
            size: info.size,
            revision: info.revision,
            isSymbolicLink: info.isSymbolicLink,
            canonicalPath: URL(fileURLWithPath: info.path).resolvingSymlinksInPath().standardizedFileURL.path,
            markdownImageRoot: root
        )
    }

    private func workspaceRoot(projectDirectory: String) async throws -> String {
        @Dependency(ProcessRunner.self) var runner
        let result = try await runner.run("/usr/bin/git", ["-C", projectDirectory, "rev-parse", "--show-toplevel"], ["LC_ALL": "C"], 5)
        try Task.checkCancellation()
        let directory: String
        if result.isSuccess {
            directory = result.stdoutString.trimmingCharacters(in: .newlines)
        } else if
            result.exitCode == 128,
            result.stderrString.hasPrefix("fatal: not a git repository (or any"),
            try !hasGitMarker(atOrAbove: projectDirectory) {
            // Git uses this diagnostic for unreadable metadata too; only proven absence permits fallback.
            directory = projectDirectory
        } else {
            throw ProcessRunnerError.executionFailed(exitCode: result.exitCode, stderr: result.stderrString)
        }
        guard directory.hasPrefix("/") else {
            throw FileBrowserError.message("The source Agent's workspace root is unavailable.")
        }
        return URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func workspaceEntry(path: String, root: String) throws -> FileBrowserEntry {
        let candidate = URL(fileURLWithPath: root).appendingPathComponent(path)
        let target = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = root == "/" ? root : root + "/"
        guard target == root || target.hasPrefix(prefix) else {
            let parent = candidate.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
            let link = URL(fileURLWithPath: parent).appendingPathComponent(candidate.lastPathComponent).path
            var linkMetadata = stat()
            guard
                parent == root || parent.hasPrefix(prefix),
                Self.kind(for: link) == .unsupported,
                lstat(link, &linkMetadata) == 0, linkMetadata.st_mode & S_IFMT == S_IFLNK,
                try metadata(link).st_mode & S_IFMT == S_IFREG else {
                throw FileBrowserError.message("The file is outside the source Agent's workspace.")
            }
            // External build artifacts open through their workspace link in Files.
            // Previewable documents and directory escapes retain canonical containment.
            return try entry(path: link)
        }
        return try entry(path: target)
    }

    private func hasGitMarker(atOrAbove directory: String) throws -> Bool {
        var current = URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL
        while true {
            try Task.checkCancellation()
            let marker = current.appendingPathComponent(".git").path
            var value = stat()
            if lstat(marker, &value) == 0 {
                return true
            }
            guard errno == ENOENT else { throw posixError(marker) }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                return false
            }
            current = parent
        }
    }

    package func localFileURL(_ info: FileBrowserEntry) throws -> URL {
        try Task.checkCancellation()
        let path = try resolve(info.path)
        let value = try metadata(path)
        guard value.st_mode & S_IFMT == S_IFREG, files.isReadableFile(atPath: path) else {
            throw FileBrowserError.message("Only readable regular files can be opened.")
        }
        guard revision(value) == info.revision else { throw FileBrowserError.message("File changed. Refresh and try again.") }
        return URL(fileURLWithPath: path)
    }

    package func localPreview(_ info: FileBrowserEntry) throws -> Data {
        let path = try localFileURL(info).path
        if let index = previews.firstIndex(where: { $0.info == info }) {
            let preview = previews.remove(at: index)
            previews.append(preview)
            return preview.data
        }
        let data = try read(path: path, offset: 0, revision: info.revision, wholeFile: true)
        previews.removeAll { $0.info.path == info.path }
        previews.append((info, data))
        if previews.count > 2 {
            previews.removeFirst()
        }
        return data
    }

    private func resolve(_ input: String) throws -> String {
        guard
            input.utf8.count <= 4_096,
            let path = RoomDirectoryPath.expanded(input, hostHome: files.homeDirectoryForCurrentUser.path)
        else { throw FileBrowserError.message("Enter an absolute Host path or ~/….") }
        return (path as NSString).standardizingPath
    }

    private func metadata(_ path: String) throws -> stat {
        var value = stat()
        guard stat(path, &value) == 0 else { throw posixError(path) }
        return value
    }

    private func revision(_ value: stat) -> String {
        "\(value.st_dev):\(value.st_ino):\(value.st_size):\(value.st_mtimespec.tv_sec):\(value.st_mtimespec.tv_nsec):\(value.st_ctimespec.tv_sec):\(value.st_ctimespec.tv_nsec)"
    }

    private func entry(path: String) throws -> FileBrowserEntry {
        let value = try metadata(path)
        var link = stat()
        let isLink = lstat(path, &link) == 0 && (link.st_mode & S_IFMT) == S_IFLNK
        let kind: FileBrowserKind
        if (value.st_mode & S_IFMT) == S_IFDIR {
            kind = .directory
        } else if (value.st_mode & S_IFMT) != S_IFREG {
            kind = .unsupported
        } else {
            kind = Self.kind(for: path)
        }
        return .init(
            path: path,
            name: (path as NSString).lastPathComponent,
            kind: kind,
            size: max(0, Int(value.st_size)),
            revision: revision(value),
            isSymbolicLink: isLink
        )
    }

    package func listedEntry(path: String, type: fsobj_type_t) throws -> FileBrowserEntry {
        // A child mount's stat can block on an unavailable NFS server. Directory
        // rows only need a path; validate metadata when the user enters it.
        if type == VDIR.rawValue {
            return .init(path: path, name: (path as NSString).lastPathComponent, kind: .directory, size: 0, revision: "")
        }
        return try entry(path: path)
    }

    private func list(path: String, offset: Int, hidden: Bool) throws -> FileBrowserListing {
        let path = try resolve(path)
        guard offset >= 0, offset <= FileBrowserLimits.maximumDirectoryEntries else {
            throw FileBrowserError.message("Invalid directory page.")
        }
        let before = try metadata(path)
        guard before.st_mode & S_IFMT == S_IFDIR else { throw FileBrowserError.message("Not a Host directory: \(path)") }
        guard files.isReadableFile(atPath: path), files.isExecutableFile(atPath: path) else {
            throw FileBrowserError.message("Cannot read Host directory: \(path)")
        }
        let directoryRevision = revision(before)
        let entries: [FileBrowserEntry]
        if
            offset > 0, let snapshot = directoryPageSnapshot,
            snapshot.path == path, snapshot.hidden == hidden, snapshot.revision == directoryRevision {
            entries = snapshot.entries
        } else {
            directoryPageSnapshot = nil
            entries = try directoryEntries(path: path, hidden: hidden).sorted {
                if ($0.kind == .directory) != ($1.kind == .directory) {
                    return $0.kind == .directory
                }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        guard try directoryRevision == revision(metadata(path)) else { throw FileBrowserError.message("Directory changed. Refresh and try again.") }
        // Reuse only continuation pages. Opening/refreshing offset zero always
        // enumerates afresh, including child metadata and hidden flags.
        if entries.count <= 10_000 {
            directoryPageSnapshot = (path, hidden, directoryRevision, entries)
        }
        var page: [FileBrowserEntry] = []
        var bytes = 0
        let encoder = JSONEncoder()
        for item in entries.dropFirst(offset).prefix(FileBrowserLimits.directoryPageSize) {
            let count = try encoder.encode(item).count
            guard bytes + count <= 128 * 1_024 else { break }
            page.append(item)
            bytes += count
        }
        let next = offset + page.count
        return .init(
            directory: path,
            homeDirectory: files.homeDirectoryForCurrentUser.path,
            entries: page,
            nextOffset: next < entries.count ? next : nil,
            revision: revision(before)
        )
    }

    private func directoryEntries(path: String, hidden: Bool) throws -> [FileBrowserEntry] {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw posixError(path) }
        defer { close(fd) }
        // Bulk attributes come from the parent filesystem, not a mounted child's
        // root. This preserves UF_HIDDEN without stat-ing potentially stalled mounts.
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = UInt32(ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS | ATTR_CMN_ERROR) | ATTR_CMN_RETURNED_ATTRS
        // FSOPT_PACK_INVAL_ATTRS fixes the packed field positions, even on errors.
        let errorOffset = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size
        let nameOffset = errorOffset + MemoryLayout<UInt32>.size
        let typeOffset = nameOffset + MemoryLayout<attrreference_t>.size
        let flagsOffset = typeOffset + MemoryLayout<fsobj_type_t>.size
        let headerSize = flagsOffset + MemoryLayout<UInt32>.size
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        var entries: [FileBrowserEntry] = []
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes {
                getattrlistbulk(fd, &attributes, $0.baseAddress, $0.count, UInt64(FSOPT_PACK_INVAL_ATTRS))
            }
            guard count >= 0 else { throw posixError(path) }
            if count == 0 {
                break
            }
            try buffer.withUnsafeBytes { bytes in
                var offset = 0
                for _ in 0..<count {
                    try Task.checkCancellation()
                    guard offset <= bytes.count - MemoryLayout<UInt32>.size else {
                        throw FileBrowserError.message("Invalid Host directory attributes.")
                    }
                    let length = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                    guard length >= headerSize, length <= bytes.count - offset else {
                        throw FileBrowserError.message("Invalid Host directory attributes.")
                    }
                    let record = UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + length])
                    offset += length
                    let returned = record.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
                    guard
                        record.loadUnaligned(fromByteOffset: errorOffset, as: UInt32.self) == 0,
                        returned.commonattr & UInt32(ATTR_CMN_NAME) != 0 else { continue }
                    let reference = record.loadUnaligned(fromByteOffset: nameOffset, as: attrreference_t.self)
                    let nameStart = nameOffset + Int(reference.attr_dataoffset)
                    let nameEnd = nameStart + Int(reference.attr_length)
                    guard nameStart >= headerSize, nameEnd > nameStart, nameEnd <= length, record[nameEnd - 1] == 0 else {
                        throw FileBrowserError.message("Invalid Host directory name.")
                    }
                    let name = String(decoding: record[nameStart..<nameEnd - 1], as: UTF8.self)
                    let flags = record.loadUnaligned(fromByteOffset: flagsOffset, as: UInt32.self)
                    guard name != ".", name != "..", hidden || (!name.hasPrefix(".") && flags & UInt32(UF_HIDDEN) == 0) else { continue }
                    guard entries.count < FileBrowserLimits.maximumDirectoryEntries else {
                        throw FileBrowserError.message("Directory is too large. Open a subfolder directly.")
                    }
                    let type = record.loadUnaligned(fromByteOffset: typeOffset, as: fsobj_type_t.self)
                    // Unreadable/broken children do not hide readable siblings.
                    if let item = try? listedEntry(path: (path as NSString).appendingPathComponent(name), type: type) {
                        entries.append(item)
                    }
                }
            }
        }
        return entries
    }

    private func read(
        path: String,
        offset: Int,
        revision expected: String,
        download: Bool = false,
        maxChunkBytes: Int? = nil,
        wholeFile: Bool = false
    ) throws -> Data {
        guard offset >= 0 else { throw FileBrowserError.message("Invalid file offset.") }
        // O_NONBLOCK + fstat avoids hanging on a FIFO or a replaced special file.
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw posixError(path) }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG else {
            throw FileBrowserError.message("Only regular files can be previewed.")
        }
        guard revision(before) == expected else { throw FileBrowserError.message("File changed. Refresh its preview.") }
        let kind = Self.kind(for: path)
        let limit = kind == .text || kind == .markdown ? FileBrowserLimits.maximumTextBytes : FileBrowserLimits.maximumPreviewBytes
        guard
            before.st_size >= 0, before.st_size <= (download ? FileBrowserLimits.maximumDownloadBytes : limit),
            download || kind != .unsupported, offset <= before.st_size else {
            throw FileBrowserError.message("This file is too large or its format cannot be previewed.")
        }
        let requestedChunkBytes: Int
        if wholeFile {
            requestedChunkBytes = limit
        } else if download, let maxChunkBytes {
            requestedChunkBytes = min(max(FileBrowserLimits.chunkBytes, maxChunkBytes), FileBrowserLimits.largeDownloadChunkBytes)
        } else {
            requestedChunkBytes = FileBrowserLimits.chunkBytes
        }
        var data = Data(count: min(requestedChunkBytes, Int(before.st_size) - offset))
        var count = 0
        while count < data.count {
            try Task.checkCancellation()
            let length = min(FileBrowserLimits.chunkBytes, data.count - count)
            let received = data.withUnsafeMutableBytes { bytes in
                pread(fd, bytes.baseAddress?.advanced(by: count), length, off_t(offset + count))
            }
            guard received >= 0 else { throw posixError(path) }
            guard received > 0 else { throw FileBrowserError.message("File changed. Refresh its preview.") }
            count += received
            if !wholeFile, !download {
                break
            }
        }
        data.count = count
        var after = stat()
        guard
            fstat(fd, &after) == 0, revision(after) == expected,
            try revision(metadata(path)) == expected else { throw FileBrowserError.message("File changed. Refresh its preview.") }
        return data
    }

    private func saveMarkdown(path: String, revision expected: String, data: Data) throws -> FileBrowserEntry {
        guard
            Self.kind(for: path) == .markdown, data.count <= FileBrowserLimits.maximumTextBytes,
            let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw FileBrowserError.message("Save requires a UTF-8 Markdown file no larger than 512 KiB.")
        }

        let target = URL(fileURLWithPath: path)
        var current = stat()
        guard lstat(path, &current) == 0, revision(current) == expected else {
            throw FileBrowserError.message("The file changed on the Host. Copy your edits before refreshing the preview.")
        }
        guard
            current.st_mode & S_IFMT == S_IFREG, current.st_size <= FileBrowserLimits.maximumTextBytes,
            files.isWritableFile(atPath: path) else {
            throw FileBrowserError.message("Only writable regular Markdown files can be saved.")
        }

        let original = try read(path: path, offset: 0, revision: expected, wholeFile: true)
        guard let originalText = String(data: original, encoding: .utf8), !originalText.contains("\0") else {
            throw FileBrowserError.message("The original Markdown file must be UTF-8.")
        }
        if original == data {
            return try entry(path: path)
        }

        let staging = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        defer { try? files.removeItem(at: staging) }
        let replacement = staging.appendingPathComponent("markdown")
        try data.write(to: replacement)
        try Task.checkCancellation()
        guard lstat(path, &current) == 0, revision(current) == expected else {
            throw FileBrowserError.message("The file changed on the Host. Copy your edits before refreshing the preview.")
        }
        _ = try files.replaceItemAt(target, withItemAt: replacement)
        return try entry(path: path)
    }

    private func search(path: String, query: String, mode: FileBrowserSearchMode, hidden: Bool) throws -> FileBrowserSearchResults {
        guard !query.isEmpty, query.utf8.count <= 512 else { throw FileBrowserError.message("Enter a search of 1–512 bytes.") }
        guard
            try entry(path: path).kind == .directory,
            files.isReadableFile(atPath: path), files.isExecutableFile(atPath: path),
            let enumerator = files.enumerator(
                at: URL(fileURLWithPath: path),
                includingPropertiesForKeys: [.isSymbolicLinkKey],
                options: hidden ? [] : [.skipsHiddenFiles]
            ) else {
            throw FileBrowserError.message("Cannot search Host directory: \(path)")
        }
        let deadline = ContinuousClock.now + .seconds(2)
        var scanned = 0
        var bytesRead = 0
        var matches: [FileBrowserSearchMatch] = []
        var truncated = false
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            guard
                scanned < FileBrowserLimits.maximumSearchEntries, matches.count < FileBrowserLimits.maximumSearchResults,
                bytesRead < 16 * 1_024 * 1_024, ContinuousClock.now < deadline else { truncated = true
                break
            }
            scanned += 1
            guard let item = try? entry(path: url.path) else { continue }
            if item.isSymbolicLink {
                enumerator.skipDescendants()
            }
            if mode == .name {
                if item.name.localizedCaseInsensitiveContains(query) {
                    matches.append(.init(entry: item))
                }
            } else if
                !item.isSymbolicLink, item.kind == .text || item.kind == .markdown,
                item.size <= FileBrowserLimits.maximumTextBytes,
                let data = try? searchData(item) {
                bytesRead += data.count
                guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else { continue }
                // One hit per file keeps response size and list identity bounded.
                if let line = text.components(separatedBy: .newlines).enumerated().first(where: { $0.element.localizedCaseInsensitiveContains(query) }) {
                    matches.append(.init(entry: item, lineNumber: line.offset + 1, lineText: String(line.element.prefix(200))))
                }
            }
        }
        // Deep paths can exceed the frame budget even with only 200 matches.
        while try JSONEncoder().encode(matches).count > 128 * 1_024 {
            matches.removeLast()
            truncated = true
        }
        return .init(matches: matches, isTruncated: truncated)
    }

    private func searchData(_ item: FileBrowserEntry) throws -> Data {
        var data = Data()
        while data.count < item.size {
            try Task.checkCancellation()
            let chunk = try read(path: item.path, offset: data.count, revision: item.revision)
            guard !chunk.isEmpty else { throw FileBrowserError.message("File changed during search.") }
            data.append(chunk)
        }
        return data
    }

    package static func kind(for path: String) -> FileBrowserKind {
        switch (path as NSString).pathExtension.lowercased() {
        case "md",
             "markdown": .markdown
        case "png",
             "jpg",
             "jpeg",
             "gif",
             "heic",
             "webp",
             "tiff",
             "bmp": .image
        case "pdf": .pdf
        case "zip",
             "gz",
             "dmg",
             "app",
             "mp4",
             "mov",
             "mp3",
             "a",
             "dylib",
             "woff",
             "ttf",
             "sqlite",
             "db": .unsupported
        default: .text // UTF-8/NUL validation rejects unknown binary formats.
        }
    }

    private func posixError(_ path: String) -> NSError {
        let code = errno
        return NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
            NSFilePathErrorKey: path,
            NSLocalizedDescriptionKey: "\(String(cString: strerror(code))): \(path)",
        ])
    }
}

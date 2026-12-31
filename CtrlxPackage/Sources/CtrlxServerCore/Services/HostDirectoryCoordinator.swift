import CtrlxNetworking
import Foundation

/// Lightweight Host-side physical Directory container abstraction.
///
/// Keyed strictly by `(Host, canonicalPath)` with symlinks resolved and distinct
/// Git worktrees treated as independent Directories (never merged by `.git` common dir).
/// Reuses existing tmux sessions + `ResourceRoom` + `FolderLayoutPersistence` without
/// introducing a separate database, Notes store, or Workflow layer.
package enum HostDirectoryPath {
    /// Tmux session option anchoring a single-directory backing session to its canonical path.
    package static let sessionOptionName = "@ctrlx-directory-path"

    /// Canonicalizes `rawPath` on the local Host: expands leading `~`, resolves symlinks
    /// along the longest existing path prefix (so non-existent worktree destinations still
    /// normalize `/var` -> `/private/var`), standardizes `.`/`..`, and strips trailing `/`.
    package static func canonicalize(_ rawPath: String?, homeDirectory: String = NSHomeDirectory()) -> String {
        let home = normalizeExistingOrPrefix(homeDirectory.isEmpty ? NSHomeDirectory() : homeDirectory)
        guard let rawPath else { return home }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return home }

        let expanded: String = if trimmed == "~" {
            home
        } else if trimmed.hasPrefix("~/") {
            home + "/" + trimmed.dropFirst(2)
        } else if trimmed.hasPrefix("/") {
            trimmed
        } else {
            home + "/" + trimmed
        }
        return normalizeExistingOrPrefix(expanded)
    }

    /// Suggested tmux session base name derived from a canonical directory path.
    package static func defaultSessionBaseName(for canonicalPath: String) -> String {
        let last = URL(fileURLWithPath: canonicalPath).lastPathComponent
        let sanitized = last.trimmingCharacters(in: .whitespacesAndNewlines)
        return sanitized.isEmpty || sanitized == "/" ? "terminal" : sanitized
    }

    private static func normalizeExistingOrPrefix(_ absolutePath: String) -> String {
        let standardized = URL(fileURLWithPath: absolutePath).standardizedFileURL.path
        let fm = FileManager.default
        if fm.fileExists(atPath: standardized) {
            return stripTrailingSlash(URL(fileURLWithPath: standardized).resolvingSymlinksInPath().path)
        }
        // Walk up to the longest existing ancestor so symlinked prefixes (e.g. /tmp -> /private/tmp)
        // normalize consistently even before a directory/worktree is created on disk.
        var tail: [String] = []
        var cursor = URL(fileURLWithPath: standardized)
        while cursor.path != "/" && !fm.fileExists(atPath: cursor.path) {
            tail.append(cursor.lastPathComponent)
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        var resolved = URL(fileURLWithPath: cursor.path).resolvingSymlinksInPath()
        for component in tail.reversed() {
            resolved.appendPathComponent(component)
        }
        return stripTrailingSlash(resolved.standardizedFileURL.path)
    }

    private static func stripTrailingSlash(_ path: String) -> String {
        var result = path
        while result.count > 1, result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}

/// Describes a live single-directory backing tmux session on a Host.
package struct HostDirectorySession: Equatable, Hashable, Sendable {
    package let sessionName: String
    package let sessionID: UUID?
    package let canonicalPath: String
}

/// Serializes concurrent directory-backed tmux session creations per canonical path on
/// a Host so two parallel launches targeting the same Directory reuse one backing session
/// instead of spawning duplicates.
package actor HostDirectoryCoordinator {
    private struct Waiter {
        package let id: UUID
        package let continuation: CheckedContinuation<Void, Never>
    }

    private var lockedPaths: Set<String> = []
    private var waitersByPath: [String: [Waiter]] = [:]
    /// Tracks recently created backing session names per canonical path until the next
    /// tmux snapshot confirms them, closing the race window between `new-session` and refresh.
    private var recentSessionsByPath: [String: HostDirectorySession] = [:]

    package func withDirectoryLock<T: Sendable>(
        canonicalPath: String,
        operation: @Sendable () async throws -> T
    ) async rethrows -> T {
        await acquire(canonicalPath)
        defer { release(canonicalPath) }
        return try await operation()
    }

    package func recordCreatedSession(_ session: HostDirectorySession) {
        recentSessionsByPath[session.canonicalPath] = session
    }

    package func recentSession(for canonicalPath: String) -> HostDirectorySession? {
        recentSessionsByPath[canonicalPath]
    }

    package func clearRecentSession(named sessionName: String) {
        recentSessionsByPath = recentSessionsByPath.filter { $0.value.sessionName != sessionName }
    }

    /// Selects an existing single-directory non-Orbie tmux session for `canonicalPath`,
    /// preserving any legacy multi-directory sessions untouched (never matching them).
    package nonisolated static func matchingSingleDirectorySession(
        for canonicalPath: String,
        panes: [PaneInfo],
        resourceRooms: [ResourceRoom] = [],
        recentSession: HostDirectorySession? = nil,
        homeDirectory: String = NSHomeDirectory()
    ) -> HostDirectorySession? {
        let nonOrbiePanes = panes.filter { $0.orbieHostID == nil && !$0.sessionName.isEmpty }
        let grouped = Dictionary(grouping: nonOrbiePanes, by: \.sessionName)
        let liveSessionNames = Set(grouped.keys)
        let liveSessionIDs = Set(nonOrbiePanes.compactMap { $0.workspaceIdentity?.sessionID })

        // 1. Prefer an existing session explicitly anchored via `@ctrlx-directory-path` whose
        //    anchor matches `canonicalPath` (and has not become multi-directory).
        for sessionName in grouped.keys.sorted() {
            guard let sessionPanes = grouped[sessionName], !sessionPanes.isEmpty else { continue }
            let anchoredPaths = Set(
                sessionPanes
                    .compactMap(\.directoryPath)
                    .map { HostDirectoryPath.canonicalize($0, homeDirectory: homeDirectory) }
            )
            if anchoredPaths.count == 1, anchoredPaths.first == canonicalPath {
                return HostDirectorySession(
                    sessionName: sessionName,
                    sessionID: sessionPanes.compactMap { $0.workspaceIdentity?.sessionID }.first,
                    canonicalPath: canonicalPath
                )
            }
        }

        // 2. Otherwise reuse an existing non-Orbie single-directory session whose panes ALL
        //    share `canonicalPath` (never hijacking legacy multi-directory sessions).
        for sessionName in grouped.keys.sorted() {
            guard let sessionPanes = grouped[sessionName], !sessionPanes.isEmpty else { continue }
            let anchoredPaths = Set(
                sessionPanes
                    .compactMap(\.directoryPath)
                    .map { HostDirectoryPath.canonicalize($0, homeDirectory: homeDirectory) }
            )
            if !anchoredPaths.isEmpty {
                // Anchored to another directory — skip.
                continue
            }
            let livePaths = Set(
                sessionPanes.compactMap { pane -> String? in
                    let trimmed = pane.currentPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return nil }
                    return HostDirectoryPath.canonicalize(trimmed, homeDirectory: homeDirectory)
                }
            )
            if livePaths.count == 1, livePaths.first == canonicalPath {
                return HostDirectorySession(
                    sessionName: sessionName,
                    sessionID: sessionPanes.compactMap { $0.workspaceIdentity?.sessionID }.first,
                    canonicalPath: canonicalPath
                )
            }
        }

        // 3. Check recently recorded in-flight creation (before tmux refresh catches up),
        //    only if still valid and not contradicted by a live session's anchor or paths.
        if let recentSession, recentSession.canonicalPath == canonicalPath {
            if let existing = grouped[recentSession.sessionName] {
                let anchored = Set(existing.compactMap(\.directoryPath).map { HostDirectoryPath.canonicalize($0, homeDirectory: homeDirectory) })
                let livePaths = Set(
                    existing.compactMap { pane -> String? in
                        let trimmed = pane.currentPath.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return nil }
                        return HostDirectoryPath.canonicalize(trimmed, homeDirectory: homeDirectory)
                    }
                )
                let matchesAnchor = !anchored.isEmpty && anchored == [canonicalPath]
                let matchesUnanchoredPaths = anchored.isEmpty && (livePaths.isEmpty || livePaths == [canonicalPath])
                if matchesAnchor || matchesUnanchoredPaths {
                    return HostDirectorySession(
                        sessionName: recentSession.sessionName,
                        sessionID: existing.compactMap { $0.workspaceIdentity?.sessionID }.first ?? recentSession.sessionID,
                        canonicalPath: canonicalPath
                    )
                }
            } else {
                return recentSession
            }
        }

        // 4. Finally check truly pane-less resource-only rooms anchored to `canonicalPath` (non-Orbie).
        //    Live sessions (including excluded legacy multi-directory sessions) are authoritative
        //    in stages 1-2 and must never be re-selected through `resourceRooms`.
        for resource in resourceRooms where resource.orbieHostID == nil {
            if liveSessionNames.contains(resource.name) || liveSessionIDs.contains(resource.id) {
                continue
            }
            let trimmed = resource.directory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if HostDirectoryPath.canonicalize(trimmed, homeDirectory: homeDirectory) == canonicalPath {
                return HostDirectorySession(
                    sessionName: resource.name,
                    sessionID: resource.id,
                    canonicalPath: canonicalPath
                )
            }
        }

        return nil
    }

    private func acquire(_ path: String) async {
        if !lockedPaths.contains(path) {
            lockedPaths.insert(path)
            return
        }
        await withCheckedContinuation { continuation in
            waitersByPath[path, default: []].append(Waiter(id: UUID(), continuation: continuation))
        }
    }

    private func release(_ path: String) {
        if var queue = waitersByPath[path], !queue.isEmpty {
            let next = queue.removeFirst()
            if queue.isEmpty {
                waitersByPath.removeValue(forKey: path)
            } else {
                waitersByPath[path] = queue
            }
            next.continuation.resume()
        } else {
            lockedPaths.remove(path)
        }
    }
}

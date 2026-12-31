import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Prevents Orbie-initiated launches from creating ordinary Agents, Orbiters,
/// or on-demand Workflow roles inside Orbie's own role directory.
package enum OrbieDirectoryGuard {
    package static let rejectionMessage = "Do not create an Agent in Orbie's own role directory. Use the project directory or the Host homeDirectory from `ctrlx orbie engines`."

    package static func isOrbieRoleDirectory(
        _ candidate: String,
        orbieDirectory: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Bool {
        guard let normalizedOrbie = canonicalPath(orbieDirectory, homeDirectory: homeDirectory) else {
            return false
        }
        return canonicalCandidates(candidate, homeDirectory: homeDirectory).contains { normalizedCandidate in
            normalizedCandidate == normalizedOrbie || normalizedCandidate.hasPrefix(normalizedOrbie + "/")
        }
    }

    package static func validateNonOrbieLaunchDirectory(
        _ candidate: String,
        orbieDirectory: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        roleName: String? = nil
    ) throws {
        guard isOrbieRoleDirectory(candidate, orbieDirectory: orbieDirectory, homeDirectory: homeDirectory) else {
            return
        }
        if let roleName, !roleName.isEmpty {
            throw AgentWorkflowError("\(roleName): \(rejectionMessage)")
        }
        throw AgentWorkflowError(rejectionMessage)
    }

    /// Launcher-effective canonicalization: expands `~`, folds `..` lexically
    /// first (matching `RoomDirectoryPath.expanded` / `RoomDirectoryResolver.resolve`),
    /// then resolves symlinks through the deepest existing ancestor, strips
    /// trailing slashes, and normalizes macOS `/tmp`, `/var`, `/etc` aliases.
    package static func canonicalPath(_ rawPath: String, homeDirectory: String) -> String? {
        guard let expanded = expandPath(rawPath, homeDirectory: homeDirectory) else { return nil }
        return finalizePath(resolveSymlinksViaExistingAncestor(URL(fileURLWithPath: expanded).standardizedFileURL.path))
    }

    /// Evaluates both launcher-effective (lexical `..` collapse before symlink
    /// resolution, e.g. `"/var/.." + orbieDirectory`) and POSIX-effective
    /// (symlink resolution before `..` collapse) interpretations so neither
    /// traversal order can slip past the guard.
    private static func canonicalCandidates(_ rawPath: String, homeDirectory: String) -> [String] {
        guard let expanded = expandPath(rawPath, homeDirectory: homeDirectory) else { return [] }
        let launcherPath = finalizePath(
            resolveSymlinksViaExistingAncestor(URL(fileURLWithPath: expanded).standardizedFileURL.path)
        )
        let posixFirst = URL(fileURLWithPath: resolveSymlinksViaExistingAncestor(expanded)).standardizedFileURL.path
        let posixPath = finalizePath(resolveSymlinksViaExistingAncestor(posixFirst))
        return launcherPath == posixPath ? [launcherPath] : [launcherPath, posixPath]
    }

    private static func expandPath(_ rawPath: String, homeDirectory: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed == "~" || trimmed.hasPrefix("~/") {
            let cleanHome = stripTrailingSlash(homeDirectory.trimmingCharacters(in: .whitespacesAndNewlines))
            guard cleanHome.hasPrefix("/") else { return nil }
            return trimmed == "~" ? cleanHome : (cleanHome == "/" ? "" : cleanHome) + String(trimmed.dropFirst())
        }
        return trimmed.hasPrefix("/") ? trimmed : nil
    }

    private static func finalizePath(_ resolved: String) -> String {
        let cleaned = stripTrailingSlash(URL(fileURLWithPath: resolved).standardizedFileURL.path)
        return AgentFolderTrustPath.normalizeMacOSSystemAlias(cleaned)
    }

    private static func resolveSymlinksViaExistingAncestor(_ path: String) -> String {
        let fm = FileManager.default
        var url = URL(fileURLWithPath: path)
        var missingComponents: [String] = []
        while url.path != "/", !fm.fileExists(atPath: url.path) {
            missingComponents.append(url.lastPathComponent)
            url.deleteLastPathComponent()
        }
        var resolved = url.resolvingSymlinksInPath()
        for component in missingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.path
    }

    private static func stripTrailingSlash(_ path: String) -> String {
        var result = path
        while result.count > 1, result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}

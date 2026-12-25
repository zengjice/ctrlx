import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation

/// Encodes project paths using Claude Code's exact `projects/` folder naming:
/// 1. Resolve symlinks (`resolvingSymlinksInPath()`).
/// 2. Replace every Unicode scalar outside ASCII `A-Za-z0-9` with `-`.
/// 3. If the sanitized name exceeds 200 characters, truncate to 200 characters
///    and append `-` plus the base-36 unsigned magnitude of the JavaScript
///    32-bit signed UTF-16 hash of the resolved path (`((h << 5) - h + c) | 0`).
public enum ClaudeProjectPathEncoder {
    private static let maxUnHashedLength = 200

    public static func encode(_ path: String) -> String {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return encodeResolvedPath(resolved)
    }

    public static func encodeResolvedPath(_ resolvedPath: String) -> String {
        var sanitized = String()
        sanitized.reserveCapacity(min(resolvedPath.count, maxUnHashedLength))
        for scalar in resolvedPath.unicodeScalars {
            let v = scalar.value
            let isASCIIAlnum = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
            sanitized.append(isASCIIAlnum ? Character(scalar) : "-")
        }
        guard sanitized.count > maxUnHashedLength else {
            return sanitized
        }
        var hash: Int32 = 0
        for unit in resolvedPath.utf16 {
            hash = ((hash &<< 5) &- hash &+ Int32(unit))
        }
        let suffix = String(abs(Int64(hash)), radix: 36)
        return String(sanitized.prefix(maxUnHashedLength)) + "-" + suffix
    }
}

public struct ClaudeForkCloneRequest: Sendable, Equatable {
    public let sourceSessionID: String
    public let sourceFilePath: String
    public let targetConfigRoot: String
    public let projectPath: String
    public let sourceWorkingDirectory: String?

    public init(
        sourceSessionID: String,
        sourceFilePath: String,
        targetConfigRoot: String,
        projectPath: String,
        sourceWorkingDirectory: String? = nil
    ) {
        self.sourceSessionID = sourceSessionID
        self.sourceFilePath = sourceFilePath
        self.targetConfigRoot = targetConfigRoot
        self.projectPath = projectPath
        self.sourceWorkingDirectory = sourceWorkingDirectory
    }
}

@DependencyClient
struct ClaudeForkCloneClient: Sendable {
    var cloneSession: @Sendable (_ request: ClaudeForkCloneRequest) async throws -> String
}

extension ClaudeForkCloneClient: DependencyKey {
    static let liveValue = Self(cloneSession: { request in
        try await Task.detached(priority: .userInitiated) {
            try ClaudeCrossAccountForkCloner.clone(request)
        }.value
    })
}

enum ClaudeCrossAccountForkCloner {
    static func clone(
        _ request: ClaudeForkCloneRequest,
        newSessionID: String = UUID().uuidString.lowercased(),
        beforeCompanionCopy: (() throws -> Void)? = nil
    ) throws -> String {
        let fm = FileManager.default
        let sourceFileURL = URL(fileURLWithPath: request.sourceFilePath).resolvingSymlinksInPath()
        let sourceProjectDir = sourceFileURL.deletingLastPathComponent()

        let rawSourceData: Data
        do {
            rawSourceData = try Data(contentsOf: sourceFileURL)
        } catch {
            throw AgentForkError("Could not read the source Claude Code transcript: \(error.localizedDescription)")
        }

        let rewrittenData = try rewriteJSONLTranscript(
            rawSourceData,
            fromSessionID: request.sourceSessionID,
            toSessionID: newSessionID,
            requireNonEmpty: true
        )

        let targetRootURL = URL(fileURLWithPath: request.targetConfigRoot).resolvingSymlinksInPath()
        let encodedTargetDirName = resolveTargetProjectDirectoryName(
            sourceProjectDirName: sourceProjectDir.lastPathComponent,
            projectPath: request.projectPath,
            sourceWorkingDirectory: request.sourceWorkingDirectory
        )
        let targetProjectsRoot = targetRootURL.appendingPathComponent("projects", isDirectory: true)
        let targetProjectDir = targetProjectsRoot.appendingPathComponent(encodedTargetDirName, isDirectory: true)

        try ensureContainedTargetDirectory(
            targetProjectsRoot: targetProjectsRoot,
            targetProjectDir: targetProjectDir,
            targetRootURL: targetRootURL,
            sourceProjectDir: sourceProjectDir
        )

        let tempFileURL = targetProjectDir.appendingPathComponent(".fork-\(newSessionID).jsonl.tmp")
        let finalFileURL = targetProjectDir.appendingPathComponent("\(newSessionID).jsonl")
        let tempCompanionURL = targetProjectDir.appendingPathComponent(".fork-\(newSessionID).dir.tmp", isDirectory: true)
        let finalCompanionURL = targetProjectDir.appendingPathComponent(newSessionID, isDirectory: true)
        let forkPaths = [tempFileURL, finalFileURL, tempCompanionURL, finalCompanionURL]
        for pathURL in forkPaths where (try? fm.attributesOfItem(atPath: pathURL.path)) != nil {
            throw AgentForkError("Refusing to overwrite an existing Claude Code session path in the target account.")
        }

        var committed = false
        defer {
            if !committed {
                try? fm.removeItem(at: tempFileURL)
                try? fm.removeItem(at: finalFileURL)
                try? fm.removeItem(at: tempCompanionURL)
                try? fm.removeItem(at: finalCompanionURL)
            }
        }

        // Write transcript atomically with 0600 permissions before committing.
        try rewrittenData.write(to: tempFileURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempFileURL.path)

        // Clone optional companion `<sourceSessionID>/` directory (subagents / tool-results)
        // if present alongside the source transcript.
        let sourceCompanionURL = sourceProjectDir.appendingPathComponent(request.sourceSessionID, isDirectory: true)
        var hasCompanion = false
        if let attrs = try? fm.attributesOfItem(atPath: sourceCompanionURL.path),
           let fileType = attrs[.type] as? FileAttributeType,
           fileType == .typeDirectory {
            let resolvedCompanion = sourceCompanionURL.resolvingSymlinksInPath()
            let resolvedParentPrefix = sourceProjectDir.resolvingSymlinksInPath().path + "/"
            guard resolvedCompanion.path.hasPrefix(resolvedParentPrefix) else {
                throw AgentForkError("The source Claude Code session companion directory points outside its project folder.")
            }
            if let beforeCompanionCopy {
                try beforeCompanionCopy()
            }
            try copyCompanionDirectory(
                from: resolvedCompanion,
                to: tempCompanionURL,
                fromSessionID: request.sourceSessionID,
                toSessionID: newSessionID
            )
            hasCompanion = true
        }

        // Commit companion dir first, then final transcript so if companion move fails
        // the transcript is never visible as an incomplete session.
        if hasCompanion {
            try fm.moveItem(at: tempCompanionURL, to: finalCompanionURL)
        }
        try fm.moveItem(at: tempFileURL, to: finalFileURL)
        committed = true
        return newSessionID
    }

    private static func ensureContainedTargetDirectory(
        targetProjectsRoot: URL,
        targetProjectDir: URL,
        targetRootURL: URL,
        sourceProjectDir: URL
    ) throws {
        let fm = FileManager.default
        let resolvedTargetRoot = targetRootURL.resolvingSymlinksInPath().path
        let targetPrefix = resolvedTargetRoot.hasSuffix("/") ? resolvedTargetRoot : resolvedTargetRoot + "/"
        let resolvedSourceProject = sourceProjectDir.resolvingSymlinksInPath().path
        let resolvedSourceParent = sourceProjectDir.deletingLastPathComponent().resolvingSymlinksInPath().path

        func validateExisting(_ candidate: URL, label: String) throws {
            guard let attrs = try? fm.attributesOfItem(atPath: candidate.path) else { return }
            let fileType = attrs[.type] as? FileAttributeType
            if fileType == .typeSymbolicLink {
                throw AgentForkError("Refusing to write into symlinked Claude Code target \(label).")
            }
            guard fileType == .typeDirectory else {
                throw AgentForkError("Expected Claude Code target \(label) to be a directory.")
            }
            let resolved = candidate.resolvingSymlinksInPath().path
            guard resolved.hasPrefix(targetPrefix) else {
                throw AgentForkError("Claude Code target \(label) resolves outside the target account directory.")
            }
            guard resolved != resolvedSourceProject && resolved != resolvedSourceParent else {
                throw AgentForkError("Claude Code target \(label) overlaps the source account directory.")
            }
        }

        try validateExisting(targetProjectsRoot, label: "projects directory")
        try validateExisting(targetProjectDir, label: "project history directory")

        try fm.createDirectory(
            at: targetProjectDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        try validateExisting(targetProjectsRoot, label: "projects directory")
        try validateExisting(targetProjectDir, label: "project history directory")
        let finalResolved = targetProjectDir.resolvingSymlinksInPath().path
        let sourcePrefix = resolvedSourceProject.hasSuffix("/") ? resolvedSourceProject : resolvedSourceProject + "/"
        guard finalResolved.hasPrefix(targetPrefix),
              finalResolved != resolvedSourceProject,
              !finalResolved.hasPrefix(sourcePrefix) else {
            throw AgentForkError("Claude Code target project directory resolves outside the isolated target account root.")
        }
    }

    static func resolveTargetProjectDirectoryName(
        sourceProjectDirName: String,
        projectPath: String,
        sourceWorkingDirectory: String?
    ) -> String {
        if let sourceWorkingDirectory, !sourceWorkingDirectory.isEmpty {
            let resolvedSource = URL(fileURLWithPath: sourceWorkingDirectory).resolvingSymlinksInPath().path
            let resolvedTarget = URL(fileURLWithPath: projectPath).resolvingSymlinksInPath().path
            if resolvedSource == resolvedTarget {
                return sourceProjectDirName
            }
        }
        let encoded = ClaudeProjectPathEncoder.encode(projectPath)
        if encoded == sourceProjectDirName {
            return sourceProjectDirName
        }
        return encoded
    }

    /// Rewrites top-level `"sessionId"` matching `fromSessionID` to `toSessionID`.
    /// Tolerates a single incomplete trailing line when the live source session is
    /// mid-append (no trailing newline), while rejecting corrupted non-final lines.
    static func rewriteJSONLTranscript(
        _ data: Data,
        fromSessionID: String,
        toSessionID: String,
        requireNonEmpty: Bool
    ) throws -> Data {
        let endedWithNewline = data.last == 0x0A
        let segments = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        var output = Data()
        output.reserveCapacity(data.count)
        var validRecordCount = 0
        var matchedSessionRecordCount = 0

        for (index, slice) in segments.enumerated() {
            var lineData = Data(slice)
            if lineData.last == 0x0D {
                lineData.removeLast()
            }
            let isBlankLine = lineData.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
            if isBlankLine {
                continue
            }
            let isLastSegment = index == segments.count - 1
            guard String(data: lineData, encoding: .utf8) != nil else {
                // Only tolerate an incomplete trailing fragment when the live source
                // session was mid-append without a terminating newline.
                if isLastSegment && !endedWithNewline {
                    break
                }
                throw AgentForkError("The source Claude Code transcript contains invalid UTF-8 bytes and cannot be forked safely.")
            }
            let parsedObject: Any
            do {
                parsedObject = try JSONSerialization.jsonObject(with: lineData)
            } catch {
                // If the live source session was mid-append on the final segment
                // (file did not end with '\n'), drop only the incomplete fragment.
                if isLastSegment && !endedWithNewline {
                    break
                }
                throw AgentForkError("The source Claude Code transcript contains a corrupted JSON record and cannot be forked safely.")
            }

            validRecordCount += 1
            if var dict = parsedObject as? [String: Any],
               let existingID = dict["sessionId"] as? String,
               existingID.caseInsensitiveCompare(fromSessionID) == .orderedSame {
                matchedSessionRecordCount += 1
                dict["sessionId"] = toSessionID
                let rewritten = try JSONSerialization.data(
                    withJSONObject: dict,
                    options: [.withoutEscapingSlashes]
                )
                output.append(rewritten)
            } else {
                output.append(lineData)
            }
            output.append(0x0A)
        }

        if requireNonEmpty {
            guard validRecordCount > 0 else {
                throw AgentForkError("The source Claude Code transcript has no valid conversation records to fork.")
            }
            guard matchedSessionRecordCount > 0 else {
                throw AgentForkError("The source Claude Code transcript does not contain any records belonging to the source session.")
            }
        }
        return output
    }

    private static func copyCompanionDirectory(
        from sourceDir: URL,
        to destinationDir: URL,
        fromSessionID: String,
        toSessionID: String
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: destinationDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let sourceRootPath = sourceDir.resolvingSymlinksInPath().path
        let sourcePrefix = sourceRootPath.hasSuffix("/") ? sourceRootPath : sourceRootPath + "/"
        var enumerationError: (any Error)?
        guard let enumerator = fm.enumerator(
            at: sourceDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [],
            errorHandler: { _, error in
                enumerationError = error
                return false
            }
        ) else {
            throw AgentForkError("Could not inspect the source Claude Code session companion directory.")
        }

        let resolvedDestinationRoot = destinationDir.resolvingSymlinksInPath().path
        let destinationPrefix = resolvedDestinationRoot.hasSuffix("/") ? resolvedDestinationRoot : resolvedDestinationRoot + "/"
        for case let itemURL as URL in enumerator {
            let values = try itemURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                let resolved = itemURL.resolvingSymlinksInPath()
                guard resolved.path.hasPrefix(sourcePrefix) else {
                    throw AgentForkError("Refusing to clone a symlink outside the source Claude Code session directory.")
                }
            }
            let itemPath = itemURL.resolvingSymlinksInPath().path
            guard itemPath.hasPrefix(sourcePrefix) else { continue }
            let relativePath = String(itemPath.dropFirst(sourcePrefix.count))
            let targetURL = destinationDir.appendingPathComponent(relativePath)
            let resolvedParent = targetURL.deletingLastPathComponent().resolvingSymlinksInPath().path
            guard resolvedParent == resolvedDestinationRoot || resolvedParent.hasPrefix(destinationPrefix) else {
                throw AgentForkError("Refusing to write companion file outside the target Claude Code session directory.")
            }
            if values.isDirectory == true {
                try fm.createDirectory(
                    at: targetURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } else if values.isRegularFile == true {
                try fm.createDirectory(
                    at: targetURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                if itemURL.pathExtension.lowercased() == "jsonl" {
                    let data = try Data(contentsOf: itemURL)
                    let rewritten = try rewriteJSONLTranscript(
                        data,
                        fromSessionID: fromSessionID,
                        toSessionID: toSessionID,
                        requireNonEmpty: false
                    )
                    try rewritten.write(to: targetURL, options: .atomic)
                } else {
                    try fm.copyItem(at: itemURL, to: targetURL)
                }
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
            }
        }
        if let enumerationError {
            throw AgentForkError("Could not copy the source Claude Code session companion directory: \(enumerationError.localizedDescription)")
        }
    }
}

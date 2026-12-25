import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation

public struct PiSession: Sendable {
    public let id: String
    public let path: String
    public let cwd: String
    public let startupArguments: [String]?

    public init(id: String, path: String, cwd: String, startupArguments: [String]?) {
        self.id = id
        self.path = path
        self.cwd = cwd
        self.startupArguments = startupArguments
    }
}

@DependencyClient
public struct PiSessionClient: Sendable {
    public var find: @Sendable (_ id: String, _ sessionsDirectory: String) async throws -> PiSession
}

extension PiSessionClient: DependencyKey {
    public static let liveValue = Self(find: { id, directory in
        try findSession(id: id, directory: directory)
    })

    static let missingSessionMessage = "The verified pi session could not be found."

    static func findSession(id: String, directory: String) throws -> PiSession {
        guard UUID(uuidString: id) != nil, directory.hasPrefix("/") else {
            throw AgentResumeConfigurationError("Invalid pi session identity or directory.")
        }
        let root = URL(fileURLWithPath: directory).resolvingSymlinksInPath()
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: root.path)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            throw AgentResumeConfigurationError(Self.missingSessionMessage)
        } catch {
            throw AgentResumeConfigurationError("The pi session directory is unavailable.")
        }
        var enumerationError: Error?
        guard
            let files = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles],
                errorHandler: { _, error in
                    let nsError = error as NSError
                    if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileReadNoSuchFileError {
                        return true
                    }
                    enumerationError = error
                    return false
                }
            ) else {
            throw AgentResumeConfigurationError("The pi session directory is unavailable.")
        }
        var found: PiSession?
        for case let file as URL in files {
            try Task.checkCancellation()
            guard
                file.pathExtension == "jsonl", file.lastPathComponent.contains(id),
                file.resolvingSymlinksInPath().path.hasPrefix(root.path + "/") else { continue }
            let session = try read(file: file, expectedID: id)
            guard found == nil else { throw AgentResumeConfigurationError("More than one pi session matches this identity.") }
            found = session
        }
        if enumerationError != nil {
            throw AgentResumeConfigurationError("The pi session directory is unavailable.")
        }
        guard let found else { throw AgentResumeConfigurationError(Self.missingSessionMessage) }
        return found
    }

    static func read(file: URL, expectedID: String) throws -> PiSession {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 1_024 * 1_024) ?? Data()
        guard
            let end = prefix.firstIndex(of: 10),
            let header = try JSONSerialization.jsonObject(with: prefix[..<end]) as? [String: Any],
            header["type"] as? String == "session", header["version"] as? Int == 3,
            header["id"] as? String == expectedID, let cwd = header["cwd"] as? String, cwd.hasPrefix("/") else {
            throw AgentResumeConfigurationError("The pi session header does not match this conversation.")
        }
        let startup = try latestStartup(handle)
        return .init(id: expectedID, path: file.path, cwd: cwd, startupArguments: startup)
    }

    /// Search backwards so a resumed long session cannot inherit an older
    /// launch from its header. Oversized tool/image records are skipped.
    private static func latestStartup(_ handle: FileHandle) throws -> [String]? {
        let budget = 1_024 * 1_024
        var offset = try handle.seekToEnd()
        var tail = Data()
        var skipping = false
        while offset > 0 {
            try Task.checkCancellation()
            let count = min(UInt64(budget), offset)
            offset -= count
            try handle.seek(toOffset: offset)
            var chunk = try handle.read(upToCount: Int(count)) ?? Data()
            chunk.append(tail)
            var end = chunk.endIndex
            while let newline = chunk[..<end].lastIndex(of: 10) {
                let line = chunk[chunk.index(after: newline)..<end]
                if
                    !skipping, line.count <= budget, line.range(of: Data("\"ctrlx.launch\"".utf8)) != nil,
                    let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                    entry["type"] as? String == "custom", entry["customType"] as? String == "ctrlx.launch",
                    let data = entry["data"] as? [String: Any] {
                    return data["complete"] as? Bool == true ? data["arguments"] as? [String] : nil
                }
                skipping = false
                end = newline
            }
            skipping = skipping || end > budget
            tail = skipping ? Data() : Data(chunk[..<end])
        }
        return nil
    }
}

extension PiPluginCore: AgentSourceSessionForking, AgentSessionResuming, AgentArchivePreviewProviding {
    static let valueOptions: Set = ["--provider", "--model", "--thinking", "--tools", "--extension", "--skill", "--prompt-template", "--theme", "--agent-dir", "--session-dir"]
    static let flagOptions: Set = ["--no-tools", "--no-skills", "--no-prompt-templates", "--no-themes"]

    func root(_ invocation: AgentResumeInvocation?) -> String {
        invocation?.configurationRoots["PI_CODING_AGENT_DIR"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pi/agent").path
    }

    func session(_ id: String, invocation: AgentResumeInvocation?) async throws -> PiSession {
        let directory = invocation?.configurationRoots["PI_CODING_AGENT_SESSION_DIR"] ?? URL(fileURLWithPath: root(invocation)).appendingPathComponent("sessions").path
        return try await sessions.find(id, directory)
    }

    private func startupArguments(_ session: PiSession, invocation: AgentResumeInvocation?, selection: AgentModelSelection? = nil) throws -> [String]? {
        guard let recorded = session.startupArguments else { return nil }
        var arguments = try Self.capture(recorded, selection: selection)
        if let directory = invocation?.configurationRoots["PI_CODING_AGENT_SESSION_DIR"], !arguments.contains("--session-dir") {
            arguments += ["--session-dir", directory]
        }
        return arguments
    }

    static func capture(_ arguments: [String], selection: AgentModelSelection? = nil) throws -> [String] {
        var overrides: [(String, String)] = []
        if let selection {
            let parts = selection.model.split(separator: "/", maxSplits: 1)
            if parts.count == 2 {
                overrides += [("--provider", String(parts[0])), ("--model", String(parts[1]))]
            }
            if let effort = selection.effort {
                overrides.append(("--thinking", effort))
            }
        }
        return try AgentResumeArguments.capture(
            arguments,
            values: valueOptions,
            flags: flagOptions,
            ignoredValues: ["--session", "--session-id", "--fork", "--name"],
            ignoredFlags: ["--continue", "--resume"],
            aliases: ["-e": "--extension", "-c": "--continue", "-r": "--resume", "-n": "--name"],
            valueOverrides: overrides
        )
    }

    public func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch {
        try await fork(sessionID: sessionID, projectPath: projectPath, invocation: nil)
    }

    public func commandForFork(sessionID: String, projectPath: String, locatingWith invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        try await fork(sessionID: sessionID, projectPath: projectPath, invocation: nil, source: invocation)
    }

    public func commandForFork(sessionID: String, projectPath: String, inheriting invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        try await fork(sessionID: sessionID, projectPath: projectPath, invocation: invocation)
    }

    private func fork(sessionID: String, projectPath: String, invocation: AgentResumeInvocation?, source: AgentResumeInvocation? = nil) async throws -> AgentForkLaunch {
        guard projectPath.hasPrefix("/") else { throw AgentResumeConfigurationError("Choose an absolute directory for pi Fork.") }
        let executable = try validatedExecutable(invocation?.executable ?? command)
        let session = try await session(sessionID, invocation: source ?? invocation)
        guard let arguments = try startupArguments(session, invocation: invocation, selection: invocation?.modelSelection) else { throw AgentResumeConfigurationError("Reload the CtrlX pi extension before Fork; the original startup options have not been confirmed.") }
        return .init(command: .init(command: executable, args: arguments + ["--fork", session.path], env: ["PI_CODING_AGENT_DIR": root(invocation)]))
    }

    public func recoveryDescriptor(sessionID: String, projectPath: String, invocation: AgentResumeInvocation?) async throws -> AgentResumeDescriptor {
        let executable = try validatedExecutable(invocation?.executable ?? command)
        let session = try await session(sessionID, invocation: invocation)
        let recorded = try startupArguments(session, invocation: invocation)
        let arguments = recorded ?? []
        return .init(
            pluginID: Self.pluginID,
            sessionID: sessionID,
            projectPath: projectPath,
            configurationRoot: root(invocation),
            usesDefaultConfiguration: invocation?.configurationRoots["PI_CODING_AGENT_DIR"] == nil,
            executable: executable,
            cliVersion: invocation?.version,
            arguments: arguments,
            automaticResumeUnavailableReason: recorded == nil ? "Reload the CtrlX pi extension to confirm this session's startup options." : nil
        )
    }

    public func manualResumeUnavailableReason(_ descriptor: AgentResumeDescriptor, unavailableCaptureReason _: String?) async -> String? {
        descriptor.automaticResumeUnavailableReason
    }

    public func commandForResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
        if let reason = descriptor.automaticResumeUnavailableReason {
            throw AgentResumeConfigurationError(reason)
        }
        guard descriptor.pluginID == Self.pluginID, descriptor.configurationRoot.hasPrefix("/"), descriptor.projectPath.hasPrefix("/") else {
            throw AgentResumeConfigurationError("Invalid pi recovery configuration.")
        }
        let executable = try validatedExecutable(descriptor.executable ?? command)
        let arguments = try Self.capture(descriptor.arguments)
        let sessionOption = arguments.firstIndex(of: "--session-dir")
        let sessionDirectory = sessionOption.map { arguments[$0 + 1] } ?? URL(fileURLWithPath: descriptor.configurationRoot).appendingPathComponent("sessions").path
        guard sessionDirectory.hasPrefix("/") else { throw AgentResumeConfigurationError("The pi session directory must be absolute.") }
        let session = try await sessions.find(descriptor.sessionID, sessionDirectory)
        return .init(command: .init(command: executable, args: arguments + ["--session", session.path], env: ["PI_CODING_AGENT_DIR": descriptor.configurationRoot]))
    }

    public func archivePreview(sessionID: String, invocation: AgentResumeInvocation?) async throws -> AgentArchivePreview? {
        let sessionPath: String
        do {
            sessionPath = try await session(sessionID, invocation: invocation).path
        } catch let error as AgentResumeConfigurationError where error.localizedDescription == PiSessionClient.missingSessionMessage {
            // Confirmed absent: brand-new Pi tab before first session file write.
            return nil
        }
        let detached = Task.detached(priority: .utility) {
            try Self.extractArchivePreviewThrowing(fromPath: sessionPath, expectedID: sessionID)
        }
        return try await withTaskCancellationHandler {
            try await detached.value
        } onCancel: {
            detached.cancel()
        }
    }

    nonisolated static func extractArchivePreview(
        fromPath path: String,
        expectedID: String,
        maxLineBytes: Int = 512 * 1_024
    ) -> AgentArchivePreview? {
        try? extractArchivePreviewThrowing(fromPath: path, expectedID: expectedID, maxLineBytes: maxLineBytes)
    }

    nonisolated static func extractArchivePreviewThrowing(
        fromPath path: String,
        expectedID: String,
        maxLineBytes: Int = 512 * 1_024
    ) throws -> AgentArchivePreview? {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize > 0 else {
            return AgentArchivePreview(hasUserMessage: false, firstPrompt: nil, lastReply: nil)
        }
        try handle.seek(toOffset: 0)

        struct PreviewBlock: Decodable {
            let type: String?
            let text: String?
        }
        struct PreviewContent: Decodable {
            let string: String?
            let blocks: [PreviewBlock]?
            init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let text = try? container.decode(String.self) {
                    self.string = text
                    self.blocks = nil
                } else {
                    self.string = nil
                    self.blocks = try container.decode([PreviewBlock].self)
                }
            }
        }
        struct PreviewMessage: Decodable {
            let role: String?
            let content: PreviewContent?

            var trimmedText: String {
                guard let content else { return "" }
                if let text = content.string {
                    return text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return (content.blocks ?? [])
                    .compactMap { $0.type == "text" ? $0.text : nil }
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            var hasMeaningfulContent: Bool {
                if !trimmedText.isEmpty {
                    return true
                }
                return (content?.blocks ?? []).contains { $0.type == "image" }
            }
        }
        struct PreviewEntry: Decodable {
            let type: String
            let version: Int?
            let id: String?
            let message: PreviewMessage?

            private enum CodingKeys: String, CodingKey { case type, version, id, message }

            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                self.type = try values.decode(String.self, forKey: .type)
                self.version = try values.decodeIfPresent(Int.self, forKey: .version)
                self.id = try values.decodeIfPresent(String.self, forKey: .id)
                self.message = type == "message" ? try values.decodeIfPresent(PreviewMessage.self, forKey: .message) : nil
            }
        }

        struct LineScanner {
            let expectedID: String
            let lineBudget: Int
            let edgeBudget = 4 * 1_024

            var isFirstLine = true
            var headerValid = false
            var hasUserMessage = false
            var sawFirstUserTurn = false
            var firstPrompt: String?
            var lastReply: String?

            var lineBuffer = Data()
            var oversizedPrefix = Data()
            var oversizedSuffix = Data()
            var lineOversized = false

            mutating func processCompletedLine() -> Bool {
                defer {
                    lineBuffer.removeAll(keepingCapacity: true)
                    oversizedPrefix.removeAll(keepingCapacity: true)
                    oversizedSuffix.removeAll(keepingCapacity: true)
                    lineOversized = false
                }
                if isFirstLine {
                    guard !lineBuffer.isEmpty || lineOversized else { return true }
                    isFirstLine = false
                    guard
                        !lineOversized,
                        let header = try? JSONDecoder().decode(PreviewEntry.self, from: lineBuffer),
                        header.type == "session", header.version == 3, header.id == expectedID else {
                        return false
                    }
                    headerValid = true
                    return true
                }
                if !lineOversized {
                    guard !lineBuffer.isEmpty else { return true }
                    guard let entry = try? JSONDecoder().decode(PreviewEntry.self, from: lineBuffer) else { return true }
                    guard entry.type == "message", let message = entry.message else { return true }
                    let text = message.trimmedText
                    if message.role == "user", message.hasMeaningfulContent {
                        hasUserMessage = true
                        if !sawFirstUserTurn {
                            sawFirstUserTurn = true
                            if !text.isEmpty {
                                firstPrompt = text
                            }
                        }
                    } else if message.role == "assistant", !text.isEmpty {
                        lastReply = text
                    }
                    return true
                }
                // Oversized line (e.g., > 512 KiB user message with embedded base64 image):
                // inspect bounded prefix + suffix without buffering the full payload in memory.
                if PiPluginCore.oversizedLineIsUserMessage(prefix: oversizedPrefix, suffix: oversizedSuffix) {
                    hasUserMessage = true
                    if !sawFirstUserTurn {
                        sawFirstUserTurn = true
                        firstPrompt = PiPluginCore.extractFirstPromptFromOversizedEdges(
                            prefix: oversizedPrefix,
                            suffix: oversizedSuffix
                        )
                    }
                }
                return true
            }

            mutating func appendFragment(_ fragment: Data.SubSequence) {
                guard !fragment.isEmpty else { return }
                if !lineOversized {
                    if lineBuffer.count + fragment.count <= lineBudget {
                        lineBuffer.append(contentsOf: fragment)
                    } else {
                        lineOversized = true
                        oversizedPrefix = Data(lineBuffer.prefix(edgeBudget))
                        if oversizedPrefix.count < edgeBudget {
                            let need = edgeBudget - oversizedPrefix.count
                            oversizedPrefix.append(contentsOf: fragment.prefix(need))
                        }
                        oversizedSuffix = Data(lineBuffer.suffix(edgeBudget))
                        oversizedSuffix.append(contentsOf: fragment.suffix(edgeBudget))
                        if oversizedSuffix.count > edgeBudget {
                            oversizedSuffix = Data(oversizedSuffix.suffix(edgeBudget))
                        }
                        lineBuffer.removeAll(keepingCapacity: false)
                    }
                } else {
                    if oversizedPrefix.count < edgeBudget {
                        let need = edgeBudget - oversizedPrefix.count
                        oversizedPrefix.append(contentsOf: fragment.prefix(need))
                    }
                    if fragment.count >= edgeBudget {
                        oversizedSuffix = Data(fragment.suffix(edgeBudget))
                    } else {
                        oversizedSuffix.append(contentsOf: fragment)
                        if oversizedSuffix.count > edgeBudget {
                            oversizedSuffix = Data(oversizedSuffix.suffix(edgeBudget))
                        }
                    }
                }
            }
        }

        let chunkSize = 256 * 1_024
        var scanner = LineScanner(expectedID: expectedID, lineBudget: max(4 * 1_024, maxLineBytes))

        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            var cursor = chunk.startIndex
            while cursor < chunk.endIndex {
                if let newline = chunk[cursor...].firstIndex(of: UInt8(ascii: "\n")) {
                    scanner.appendFragment(chunk[cursor..<newline])
                    if !scanner.processCompletedLine() {
                        throw AgentResumeConfigurationError("The pi session header does not match this conversation.")
                    }
                    cursor = chunk.index(after: newline)
                } else {
                    scanner.appendFragment(chunk[cursor..<chunk.endIndex])
                    break
                }
            }
        }
        if !scanner.lineBuffer.isEmpty || scanner.lineOversized {
            if !scanner.processCompletedLine() {
                throw AgentResumeConfigurationError("The pi session header does not match this conversation.")
            }
        }

        guard scanner.headerValid else {
            throw AgentResumeConfigurationError("The pi session header does not match this conversation.")
        }
        return AgentArchivePreview(
            hasUserMessage: scanner.hasUserMessage,
            firstPrompt: scanner.firstPrompt,
            lastReply: scanner.lastReply
        )
    }

    private nonisolated static func oversizedLineIsUserMessage(prefix: Data, suffix: Data) -> Bool {
        let prefixText = decodeEdgeUTF8(prefix, trimLeading: false)
        let suffixText = decodeEdgeUTF8(suffix, trimLeading: true)
        let combined = prefixText + "\n" + suffixText
        if combined.contains("\"type\":\"custom\"") || combined.contains("\"type\": \"custom\"") {
            return false
        }
        let isMessage = combined.contains("\"type\":\"message\"") || combined.contains("\"type\": \"message\"")
        let isUser = combined.contains("\"role\":\"user\"") || combined.contains("\"role\": \"user\"")
        let isNonUser = combined.contains("\"role\":\"assistant\"")
            || combined.contains("\"role\": \"assistant\"")
            || combined.contains("\"role\":\"toolResult\"")
            || combined.contains("\"role\": \"toolResult\"")
        return isMessage && isUser && !isNonUser
    }

    private nonisolated static func extractFirstPromptFromOversizedEdges(prefix: Data, suffix: Data) -> String? {
        let prefixText = decodeEdgeUTF8(prefix, trimLeading: false)
        if let text = extractJSONStringValue(forKey: "text", in: prefixText) {
            return text
        }
        let suffixText = decodeEdgeUTF8(suffix, trimLeading: true)
        return extractJSONStringValue(forKey: "text", in: suffixText)
    }

    private nonisolated static func extractJSONStringValue(forKey key: String, in text: String) -> String? {
        let token = "\"\(key)\""
        var searchStart = text.startIndex
        while let range = text.range(of: token, range: searchStart..<text.endIndex) {
            searchStart = range.upperBound
            var idx = range.upperBound
            while idx < text.endIndex, text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex, text[idx] == ":" else { continue }
            idx = text.index(after: idx)
            while idx < text.endIndex, text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex, text[idx] == "\"" else { continue }
            let startQuote = idx
            idx = text.index(after: idx)
            var escaped = false
            while idx < text.endIndex {
                let ch = text[idx]
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    let rawLiteral = String(text[startQuote...idx])
                    if let decoded = try? JSONDecoder().decode(String.self, from: Data(rawLiteral.utf8)) {
                        let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            return trimmed
                        }
                    }
                    break
                }
                idx = text.index(after: idx)
            }
        }
        return nil
    }

    private nonisolated static func decodeEdgeUTF8(_ data: Data, trimLeading: Bool) -> String {
        guard !data.isEmpty else { return "" }
        for lead in 0..<(trimLeading ? 4 : 1) {
            var candidate = lead > 0 ? data.dropFirst(min(lead, data.count)) : data
            for _ in 0..<4 {
                if let text = String(bytes: candidate, encoding: .utf8) {
                    return text
                }
                guard !candidate.isEmpty else { break }
                candidate = candidate.dropLast()
            }
        }
        return ""
    }

    private func validatedExecutable(_ executable: String) throws -> String {
        guard !["node", "bun"].contains(URL(fileURLWithPath: executable).lastPathComponent) else {
            throw AgentResumeConfigurationError("The pi CLI launcher has not been verified. Fork or Resume cannot use its JavaScript runtime.")
        }
        return executable
    }
}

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

    static func findSession(id: String, directory: String) throws -> PiSession {
        guard UUID(uuidString: id) != nil, directory.hasPrefix("/") else {
            throw AgentResumeConfigurationError("Invalid pi session identity or directory.")
        }
        let root = URL(fileURLWithPath: directory).resolvingSymlinksInPath()
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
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
        guard let found else { throw AgentResumeConfigurationError("The verified pi session could not be found.") }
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

extension PiPluginCore: AgentSourceSessionForking, AgentSessionResuming {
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

    private func validatedExecutable(_ executable: String) throws -> String {
        guard !["node", "bun"].contains(URL(fileURLWithPath: executable).lastPathComponent) else {
            throw AgentResumeConfigurationError("The pi CLI launcher has not been verified. Fork or Resume cannot use its JavaScript runtime.")
        }
        return executable
    }
}

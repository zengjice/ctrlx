import CtrlxNetworking
import Foundation

/// Secrets in the process environment stay on the Host and are never serialized.
public struct AgentModelContext: Sendable {
    /// Verified live process metadata for an already-running Agent pane so
    /// plugins with a local control plane (such as Antigravity's loopback
    /// Language Server) can read the running process's model catalog directly
    /// without spawning a cold CLI subprocess.
    public struct LiveSession: Sendable, Equatable {
        public let paneID: String
        public let processID: String
        public let runtimeID: String
        public let conversationID: String?

        public init(paneID: String, processID: String, runtimeID: String, conversationID: String? = nil) {
            self.paneID = paneID
            self.processID = processID
            self.runtimeID = runtimeID
            self.conversationID = conversationID
        }
    }

    public let invocation: AgentResumeInvocation
    public let environment: [String: String]
    public let directory: String
    /// Metadata can come from an updated CLI while input still targets the original process.
    public let discoveryExecutable: String
    public let discoveryVersion: String?
    public let liveSession: LiveSession?

    public init(
        invocation: AgentResumeInvocation,
        environment: [String: String],
        directory: String,
        discoveryExecutable: String? = nil,
        discoveryVersion: String? = nil,
        liveSession: LiveSession? = nil
    ) {
        self.invocation = invocation
        self.environment = environment
        self.directory = directory
        self.discoveryExecutable = discoveryExecutable ?? invocation.executable
        self.discoveryVersion = discoveryVersion ?? invocation.version
        self.liveSession = liveSession
    }

    public func withLiveSession(_ liveSession: LiveSession?) -> Self {
        Self(
            invocation: invocation,
            environment: environment,
            directory: directory,
            discoveryExecutable: discoveryExecutable,
            discoveryVersion: discoveryVersion,
            liveSession: liveSession
        )
    }
}

public struct AgentModelTerminal: Sendable {
    public struct Screen: Sendable {
        public let ansi: String
        public let width: Int
        public let height: Int

        public init(ansi: String, width: Int, height: Int) {
            self.ansi = ansi
            self.width = width
            self.height = height
        }
    }

    /// Styled cells allow native pickers to verify their highlighted option.
    public let readScreen: @Sendable () async throws -> Screen?

    public let read: @Sendable () async throws -> [String]
    public let submit: @Sendable (String) async throws -> Void
    public let send: @Sendable ([TmuxKey]) async throws -> Void
    /// Expected selection known to the caller before opening a native picker menu.
    /// Plugins whose header may be scrolled off-screen verify this against the
    /// authoritative menu before sending any committing key.
    public let expectedSelection: AgentModelSelection?

    public init(
        read: @escaping @Sendable () async throws -> [String],
        submit: @escaping @Sendable (String) async throws -> Void,
        send: @escaping @Sendable ([TmuxKey]) async throws -> Void,
        readScreen: @escaping @Sendable () async throws -> Screen? = { nil },
        expectedSelection: AgentModelSelection? = nil
    ) {
        self.read = read
        self.submit = submit
        self.send = send
        self.readScreen = readScreen
        self.expectedSelection = expectedSelection
    }

    public static func commandBytes(_ command: String) throws -> Data {
        guard
            command == "/model" || command.hasPrefix("/model ") || command == "/models" || command == "/variants", command.utf8.count <= 1_024,
            !command.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw AgentModelError("Invalid model command.")
        }
        return Data("\u{1b}[200~\(command)\u{1b}[201~\r".utf8)
    }

    public func wait<T: Sendable>(_ parse: @Sendable ([String]) -> T?) async throws -> T {
        for _ in 0..<20 {
            try Task.checkCancellation()
            if let value = try parse(await read()) {
                return value
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AgentModelError("The Agent did not confirm the model change. Check its terminal before trying again.")
    }
}

/// Optional capability; sidecars and older native CLIs need not implement it.
public protocol AgentModelProviding: PluginCore {
    /// Installed metadata command for an already identified Agent process.
    nonisolated var modelDiscoveryCommand: String? { get }
    nonisolated var modelComposer: AgentWorkflowComposer { get }
    nonisolated func modelRuntimeIssue(_ context: AgentModelContext) -> String?
    /// Async variant allowing plugins that perform empirical binary probes
    /// (e.g., Antigravity newer releases, `R15`) to check compatibility off the
    /// main thread without blocking `@MainActor` UI paths.
    func resolveModelRuntimeIssue(_ context: AgentModelContext) async -> String?
    /// Runs lightweight prerequisite checks (such as managed-account isolation
    /// verification or required API key environment presence) that must hold
    /// even when reusing a shared cached catalog.
    func validateModelDiscoveryPrerequisites(_ context: AgentModelContext) async throws
    func modelOptions(_ context: AgentModelContext) async throws -> [AgentModelOption]
    nonisolated func modelSelection(lines: [String], models: [AgentModelOption]) -> AgentModelSelection?
    nonisolated func modelSwitchIssue(lines: [String], models: [AgentModelOption]) -> String?
    nonisolated func isModelPicker(lines: [String], models: [AgentModelOption]) -> Bool
    func selectModel(_ selection: AgentModelSelection, models: [AgentModelOption], terminal: AgentModelTerminal) async throws -> AgentModelSelection

    /// Whether this Agent supports applying a validated `AgentModelSelection`
    /// via launch-time CLI flags without stripping required plugin arguments.
    nonisolated var supportsLaunchModelSelection: Bool { get }

    /// Returns a copy of `command` configured to launch with `selection`.
    nonisolated func applyingLaunchModel(_ selection: AgentModelSelection, to command: LaunchCommand) throws -> LaunchCommand

    func readNativeModels(
        _ context: AgentSessionControlContext,
        forceRefresh: Bool
    ) async throws -> AgentNativeModelState?

    func selectModelNative(
        _ selection: AgentModelSelection,
        expectedSelection: AgentModelSelection?,
        context: AgentSessionControlContext,
        beforeWrite: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<AgentModelSelection>
}

public extension AgentModelProviding {
    nonisolated var modelDiscoveryCommand: String? {
        nil
    }

    nonisolated var supportsLaunchModelSelection: Bool {
        false
    }

    nonisolated func applyingLaunchModel(_: AgentModelSelection, to _: LaunchCommand) throws -> LaunchCommand {
        throw AgentModelError("This Agent does not support launch-time model selection.")
    }

    nonisolated func modelSwitchIssue(lines _: [String], models _: [AgentModelOption]) -> String? {
        nil
    }

    nonisolated func isModelPicker(lines _: [String], models _: [AgentModelOption]) -> Bool {
        false
    }

    func readNativeModels(
        _: AgentSessionControlContext,
        forceRefresh _: Bool
    ) async throws -> AgentNativeModelState? {
        nil
    }

    func selectModelNative(
        _: AgentModelSelection,
        expectedSelection _: AgentModelSelection?,
        context _: AgentSessionControlContext,
        beforeWrite _: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<AgentModelSelection> {
        .unsupported(reason: "Native model switching is not supported by this Agent.")
    }

    func resolveModelRuntimeIssue(_ context: AgentModelContext) async -> String? {
        modelRuntimeIssue(context)
    }

    func validateModelDiscoveryPrerequisites(_: AgentModelContext) async throws {}
}

public struct AgentModelError: Error, LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

/// Shared argument-stripping helper for additive launch-time model injection.
public enum AgentLaunchModelArguments {
    public static func stripping(
        valueFlags: Set<String>,
        configFlags: Set<String> = [],
        configKeys: Set<String> = [],
        from arguments: [String]
    ) -> [String] {
        var result: [String] = []
        var index = 0
        while index < arguments.count {
            let value = arguments[index]
            if value == "--" {
                result.append(contentsOf: arguments[index...])
                break
            }
            if valueFlags.contains(value) {
                index += min(2, arguments.count - index)
                continue
            }
            if valueFlags.contains(where: { value.hasPrefix($0 + "=") }) {
                index += 1
                continue
            }
            if !configFlags.isEmpty, !configKeys.isEmpty {
                if configFlags.contains(value), index + 1 < arguments.count {
                    let entry = arguments[index + 1]
                    if configKeys.contains(where: { entry.hasPrefix($0 + "=") }) {
                        index += 2
                        continue
                    }
                }
                if
                    let flag = configFlags.first(where: { value.hasPrefix($0 + "=") }),
                    configKeys.contains(where: { String(value.dropFirst(flag.count + 1)).hasPrefix($0 + "=") }) {
                    index += 1
                    continue
                }
            }
            result.append(value)
            index += 1
        }
        return result
    }
}

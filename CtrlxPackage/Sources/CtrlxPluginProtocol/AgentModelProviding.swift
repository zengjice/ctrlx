import CtrlxNetworking
import Foundation

/// Secrets in the process environment stay on the Host and are never serialized.
public struct AgentModelContext: Sendable {
    public let invocation: AgentResumeInvocation
    public let environment: [String: String]
    public let directory: String
    /// Metadata can come from an updated CLI while input still targets the original process.
    public let discoveryExecutable: String
    public let discoveryVersion: String?

    public init(invocation: AgentResumeInvocation, environment: [String: String], directory: String, discoveryExecutable: String? = nil, discoveryVersion: String? = nil) {
        self.invocation = invocation
        self.environment = environment
        self.directory = directory
        self.discoveryExecutable = discoveryExecutable ?? invocation.executable
        self.discoveryVersion = discoveryVersion ?? invocation.version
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
    func modelOptions(_ context: AgentModelContext) async throws -> [AgentModelOption]
    nonisolated func modelSelection(lines: [String], models: [AgentModelOption]) -> AgentModelSelection?
    nonisolated func modelSwitchIssue(lines: [String], models: [AgentModelOption]) -> String?
    nonisolated func isModelPicker(lines: [String], models: [AgentModelOption]) -> Bool
    func selectModel(_ selection: AgentModelSelection, models: [AgentModelOption], terminal: AgentModelTerminal) async throws -> AgentModelSelection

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

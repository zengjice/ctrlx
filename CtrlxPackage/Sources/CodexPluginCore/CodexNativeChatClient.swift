import CtrlxCommon
import CtrlxNetworking
import Dependencies
import DependenciesMacros
import Foundation
#if os(macOS)
    import CtrlxSimulatorProtocol
    import Darwin
#endif

public struct CodexNativeChatBinding: Codable, Sendable, Equatable {
    public let runtimeID: String
    public let serverPID: Int32
    public let serverRuntimeID: String
    public let socketPath: String
    public let tuiSocketPath: String?
    public let conversationID: String?
    public let resumingWithHookBypass: Bool?

    public init(runtimeID: String, serverPID: Int32, serverRuntimeID: String, socketPath: String, tuiSocketPath: String? = nil, conversationID: String? = nil, resumingWithHookBypass: Bool? = nil) {
        self.runtimeID = runtimeID
        self.serverPID = serverPID
        self.serverRuntimeID = serverRuntimeID
        self.socketPath = socketPath
        self.tuiSocketPath = tuiSocketPath
        self.conversationID = conversationID
        self.resumingWithHookBypass = resumingWithHookBypass
    }

    /// Also used by the native rollout reader. A shared daemon is never eligible.
    public static func read(processID: Int32, runtimeID: String) -> Self? {
        #if os(macOS)
            guard
                let record = AgentNativeProcessRecord.read(directory: "/tmp/ctrlx-native-chat-\(getuid())", processID: processID, runtimeID: runtimeID),
                let binding = try? JSONDecoder().decode(Self.self, from: record.data) else { return nil }
            var socket = stat()
            guard
                lstat(binding.socketPath, &socket) == 0, socket.st_mode & S_IFMT == S_IFSOCK,
                socket.st_uid == getuid(), socket.st_mode & 0o077 == 0 else { return nil }
            return binding
        #else
            return nil
        #endif
    }
}

public struct CodexNativeChatReceipt: Decodable, Sendable {
    public enum State: String, Decodable, Sendable {
        case accepted
        case notSent
        case uncertain
    }

    public let state: State
    public let turnID: String?
    public let issue: String?

    public init(state: State, turnID: String? = nil, issue: String? = nil) {
        self.state = state
        self.turnID = turnID
        self.issue = issue
    }
}

@DependencyClient
public struct CodexNativeChatClient: Sendable {
    public var binding: @Sendable (_ processID: Int32, _ runtimeID: String) async -> CodexNativeChatBinding?
    /// Synchronous recheck at the terminal process-launch boundary.
    public var bindingAtLaunch: @Sendable (_ processID: Int32, _ runtimeID: String) -> CodexNativeChatBinding?
    public var submit: @Sendable (
        _ instance: AgentWorkflowInstance, _ id: UUID, _ file: URL,
        _ beforeWrite: @escaping @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void
    ) async throws -> CodexNativeChatReceipt
}

extension CodexNativeChatClient: DependencyKey {
    public static let liveValue = Self(binding: { processID, runtimeID in
        await CodexNativeChatBindingReader.shared.read(processID, runtimeID)
    }, bindingAtLaunch: { CodexNativeChatBinding.read(processID: $0, runtimeID: $1) }, submit: { instance, id, file, beforeWrite in
        guard let launcher = CodexNativeChatLaunch.launcherPath else {
            return .init(state: .notSent, issue: "The native Chat launcher is unavailable.")
        }
        @Dependency(ProcessRunner.self) var processes
        let result = try await processes.runWithLaunch(
            "/usr/bin/python3", ["-I", launcher, "submit", String(instance.processID), instance.processRuntimeID, instance.conversationID, id.uuidString, file.path],
            nil, 20, beforeWrite
        )
        guard
            result.isSuccess, !result.outputTruncated,
            let receipt = try? JSONDecoder().decode(CodexNativeChatReceipt.self, from: result.stdout),
            receipt.state != .accepted || receipt.turnID?.isEmpty == false else {
            return .init(state: .uncertain, issue: "Codex did not confirm the native message. Check its conversation before sending again.")
        }
        return receipt
    })

    public static let testValue = Self(binding: { _, _ in nil }, bindingAtLaunch: { _, _ in nil }, submit: { _, _, _, _ in
        throw AgentWorkflowError("Native Chat submission is not configured.")
    })
}

private actor CodexNativeChatBindingReader {
    static let shared = CodexNativeChatBindingReader()
    func read(_ pid: Int32, _ runtimeID: String) -> CodexNativeChatBinding? {
        CodexNativeChatBinding.read(processID: pid, runtimeID: runtimeID)
    }
}

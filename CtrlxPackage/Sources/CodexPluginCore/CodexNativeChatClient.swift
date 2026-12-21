import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation
import os
#if os(macOS)
    import CtrlxSimulatorProtocol
    import Darwin
#endif

public enum CodexNativeSelectionState: String, Codable, Sendable, Equatable {
    case initial
    case switching
    case verified
    case unverified
}

public struct CodexNativeControlCapabilities: Codable, Sendable, Equatable {
    public let threadNameSet: Bool
    public let threadSettingsUpdate: Bool
    public let modelList: Bool
    public let threadReadSettings: Bool

    public var supportsNativeRename: Bool {
        threadNameSet && threadReadSettings
    }

    public var supportsNativeModelRead: Bool {
        modelList && threadReadSettings
    }

    public var supportsWorkingModelSwitch: Bool {
        threadSettingsUpdate && threadReadSettings
    }

    public init(
        threadNameSet: Bool = false,
        threadSettingsUpdate: Bool = false,
        modelList: Bool = false,
        threadReadSettings: Bool = false
    ) {
        self.threadNameSet = threadNameSet
        self.threadSettingsUpdate = threadSettingsUpdate
        self.modelList = modelList
        self.threadReadSettings = threadReadSettings
    }
}

public struct CodexNativeChatBinding: Codable, Sendable, Equatable {
    public let runtimeID: String
    public let serverPID: Int32
    public let serverRuntimeID: String
    public let socketPath: String
    public let tuiSocketPath: String?
    public let conversationID: String?
    public let resumingWithHookBypass: Bool?
    public let selectionState: CodexNativeSelectionState?
    public let hasHadConversation: Bool?
    public let selectionEpoch: Int?
    public let controlCapabilities: CodexNativeControlCapabilities?

    public init(
        runtimeID: String,
        serverPID: Int32,
        serverRuntimeID: String,
        socketPath: String,
        tuiSocketPath: String? = nil,
        conversationID: String? = nil,
        resumingWithHookBypass: Bool? = nil,
        selectionState: CodexNativeSelectionState? = nil,
        hasHadConversation: Bool? = nil,
        selectionEpoch: Int? = nil,
        controlCapabilities: CodexNativeControlCapabilities? = nil
    ) {
        self.runtimeID = runtimeID
        self.serverPID = serverPID
        self.serverRuntimeID = serverRuntimeID
        self.socketPath = socketPath
        self.tuiSocketPath = tuiSocketPath
        self.conversationID = conversationID
        self.resumingWithHookBypass = resumingWithHookBypass
        self.selectionState = selectionState
        self.hasHadConversation = hasHadConversation
        self.selectionEpoch = selectionEpoch
        self.controlCapabilities = controlCapabilities
    }

    /// Four-state control-plane identity derived strictly from monotonic binding fields.
    /// Legacy bindings lacking `selectionState` with `conversationID == nil` classify as `.unknown`.
    public var identityState: AgentConversationIdentityState {
        if let selectionState {
            switch selectionState {
            case .switching:
                return .switching
            case .unverified:
                return .unknown
            case .initial:
                if hasHadConversation == false, (selectionEpoch ?? 0) == 0, conversationID?.isEmpty != false {
                    return .initialUnbound
                }
                return .unknown
            case .verified:
                if let conversationID, !conversationID.isEmpty {
                    return .verified(conversationID)
                }
                return .unknown
            }
        }
        if let conversationID, !conversationID.isEmpty {
            return .verified(conversationID)
        }
        return .unknown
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

private struct CodexNativeRenamePayload: Decodable {
    let state: String
    let title: String?
    let fallbackEligible: Bool?
    let issue: String?
}

private struct CodexNativeModelsPayload: Decodable {
    struct Option: Decodable {
        let id: String
        let name: String
        let efforts: [String]
        let defaultEffort: String?
        let contextWindowTokens: Int?
    }

    let state: String
    let conversationID: String?
    let allowsSwitchWhileWorking: Bool?
    let models: [Option]?
    let selection: AgentModelSelection?
    let issue: String?
}

private struct CodexNativeSetModelPayload: Decodable {
    let state: String
    let selection: AgentModelSelection?
    let fallbackEligible: Bool?
    let issue: String?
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
    public var rename: @Sendable (
        _ processID: Int32, _ runtimeID: String, _ conversationID: String, _ titleFile: URL, _ timeout: TimeInterval,
        _ beforeWrite: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<String> = { _, _, _, _, _, _ in
        .unsupported(reason: "Native session renaming is not configured.")
    }

    public var readModels: @Sendable (
        _ processID: Int32, _ runtimeID: String, _ conversationID: String, _ timeout: TimeInterval
    ) async throws -> AgentNativeModelState? = { _, _, _, _ in nil }
    public var setModel: @Sendable (
        _ processID: Int32, _ runtimeID: String, _ conversationID: String, _ payloadFile: URL, _ timeout: TimeInterval,
        _ beforeWrite: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<AgentModelSelection> = { _, _, _, _, _, _ in
        .unsupported(reason: "Native model switching is not configured.")
    }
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
    }, rename: { processID, runtimeID, conversationID, titleFile, timeout, beforeWrite in
        guard let launcher = CodexNativeChatLaunch.launcherPath else {
            return .notSent(reason: "The native Chat launcher is unavailable.", fallbackEligible: true)
        }
        @Dependency(ProcessRunner.self) var processes
        let initialRemaining = AgentControlLiveCheck.remainingSeconds(fallbackTimeout: timeout)
        guard initialRemaining >= 0.5 else {
            return .deferred(reason: "The session rename timed out before sending.", canRetry: true)
        }
        let launched = OSAllocatedUnfairLock(initialState: false)
        let wrappedBeforeWrite: AgentControlBeforeWrite = { launch in
            try beforeWrite {
                try launch()
                launched.withLock { $0 = true }
            }
        }
        let baseArgs = ["-I", launcher, "rename", String(processID), runtimeID, conversationID, titleFile.path]
        let initialHelperTimeout = max(0.25, initialRemaining - 0.25)
        let result: ProcessResult
        do {
            result = try await processes.runWithPreparedLaunch(
                "/usr/bin/python3",
                baseArgs + [String(format: "%.2f", initialHelperTimeout)],
                nil,
                initialRemaining,
                {
                    try await AgentControlLiveCheck.verifyBeforeWrite?()
                    let remaining = AgentControlLiveCheck.remainingSeconds(fallbackTimeout: timeout)
                    guard remaining >= 0.5 else {
                        throw AgentControlDeferredError("The session rename timed out before sending.")
                    }
                    let helperTimeout = max(0.25, remaining - 0.25)
                    return (baseArgs + [String(format: "%.2f", helperTimeout)], remaining)
                },
                wrappedBeforeWrite
            )
        } catch let deferred as AgentControlDeferredError where !launched.withLock({ $0 }) {
            return .deferred(reason: deferred.message, canRetry: true)
        } catch {
            if launched.withLock({ $0 }) {
                return .uncertain(reason: "Codex did not confirm the session rename before timing out. Check the session title before retrying.")
            }
            return .notSent(reason: error.localizedDescription, fallbackEligible: false)
        }
        guard
            result.isSuccess, !result.outputTruncated,
            let payload = try? JSONDecoder().decode(CodexNativeRenamePayload.self, from: result.stdout) else {
            return launched.withLock { $0 }
                ? .uncertain(reason: "Codex did not confirm the session rename. Check the session title before retrying.")
                : .notSent(reason: "Failed to run the native rename helper.", fallbackEligible: false)
        }
        switch payload.state {
        case "applied":
            guard let title = payload.title, !title.isEmpty else {
                return .uncertain(reason: "Codex did not confirm the updated conversation title.")
            }
            return .applied(title)
        case "unsupported":
            return .unsupported(reason: payload.issue ?? "Native session renaming is unsupported.")
        case "rejected":
            return .rejected(reason: payload.issue ?? "Codex rejected the session rename.")
        case "notSent":
            return .notSent(
                reason: payload.issue ?? "The session rename was cancelled before sending.",
                fallbackEligible: payload.fallbackEligible == true
            )
        default:
            return .uncertain(reason: payload.issue ?? "Codex did not confirm the session rename.")
        }
    }, readModels: { processID, runtimeID, conversationID, timeout in
        guard let launcher = CodexNativeChatLaunch.launcherPath else { return nil }
        guard timeout >= 0.5 else {
            throw AgentModelError("Model controls timed out before reading native state.")
        }
        @Dependency(ProcessRunner.self) var processes
        let processTimeout = timeout
        let result = try await processes.runBoundedCancellable(
            "/usr/bin/python3",
            ["-I", launcher, "models", String(processID), runtimeID, conversationID, String(format: "%.2f", processTimeout)],
            nil,
            processTimeout + 0.5,
            2 * 1_024 * 1_024
        )
        guard
            result.isSuccess, !result.outputTruncated,
            let payload = try? JSONDecoder().decode(CodexNativeModelsPayload.self, from: result.stdout) else {
            throw AgentModelError("Codex native model inspection failed. Refresh before trying again.")
        }
        switch payload.state {
        case "unsupported":
            return nil
        case "ok":
            guard let models = payload.models, !models.isEmpty else {
                return nil
            }
            guard let verifiedID = payload.conversationID, verifiedID == conversationID else {
                throw AgentModelError("The active conversation changed. Reopen its model controls.")
            }
            let options = models.map {
                AgentModelOption(
                    id: $0.id,
                    name: $0.name,
                    efforts: $0.efforts,
                    defaultEffort: $0.defaultEffort,
                    contextWindowTokens: $0.contextWindowTokens
                )
            }
            return AgentNativeModelState(
                models: options,
                selection: payload.selection,
                conversationID: verifiedID,
                allowsSwitchWhileWorking: payload.allowsSwitchWhileWorking == true
            )
        case "notSent":
            throw AgentModelError(payload.issue ?? "The active Codex conversation is no longer loaded. Refresh model controls before trying again.")
        default:
            throw AgentModelError(payload.issue ?? "Codex native model inspection failed. Refresh before trying again.")
        }
    }, setModel: { processID, runtimeID, conversationID, payloadFile, timeout, beforeWrite in
        guard let launcher = CodexNativeChatLaunch.launcherPath else {
            return .notSent(reason: "The native Chat launcher is unavailable.", fallbackEligible: true)
        }
        @Dependency(ProcessRunner.self) var processes
        let initialRemaining = AgentControlLiveCheck.remainingSeconds(fallbackTimeout: timeout)
        guard initialRemaining >= 0.5 else {
            return .deferred(reason: "Model switch timed out before sending.", canRetry: true)
        }
        let launched = OSAllocatedUnfairLock(initialState: false)
        let wrappedBeforeWrite: AgentControlBeforeWrite = { launch in
            try beforeWrite {
                try launch()
                launched.withLock { $0 = true }
            }
        }
        let baseArgs = ["-I", launcher, "set-model", String(processID), runtimeID, conversationID, payloadFile.path]
        let initialHelperTimeout = max(0.25, initialRemaining - 0.25)
        let result: ProcessResult
        do {
            result = try await processes.runWithPreparedLaunch(
                "/usr/bin/python3",
                baseArgs + [String(format: "%.2f", initialHelperTimeout)],
                nil,
                initialRemaining,
                {
                    let remaining = AgentControlLiveCheck.remainingSeconds(fallbackTimeout: timeout)
                    guard remaining >= 0.5 else {
                        throw AgentControlDeferredError("Model switch timed out before sending.")
                    }
                    let helperTimeout = max(0.25, remaining - 0.25)
                    return (baseArgs + [String(format: "%.2f", helperTimeout)], remaining)
                },
                wrappedBeforeWrite
            )
        } catch let deferred as AgentControlDeferredError where !launched.withLock({ $0 }) {
            return .deferred(reason: deferred.message, canRetry: true)
        } catch {
            if launched.withLock({ $0 }) {
                return .uncertain(reason: "Codex did not confirm the model change before timing out. Refresh model controls before retrying.")
            }
            return .notSent(reason: error.localizedDescription, fallbackEligible: false)
        }
        guard
            result.isSuccess, !result.outputTruncated,
            let payload = try? JSONDecoder().decode(CodexNativeSetModelPayload.self, from: result.stdout) else {
            return launched.withLock { $0 }
                ? .uncertain(reason: "Codex did not confirm the model change. Refresh model controls before retrying.")
                : .notSent(reason: "Failed to run the native model update helper.", fallbackEligible: false)
        }
        switch payload.state {
        case "applied":
            guard let selection = payload.selection else {
                return .uncertain(reason: "Codex did not confirm the updated model settings.")
            }
            return .applied(selection)
        case "unsupported":
            return .unsupported(reason: payload.issue ?? "Native model switching is unsupported.")
        case "rejected":
            return .rejected(reason: payload.issue ?? "Codex rejected the model change.")
        case "notSent":
            return .notSent(
                reason: payload.issue ?? "The model update was cancelled before sending.",
                fallbackEligible: payload.fallbackEligible == true
            )
        default:
            return .uncertain(reason: payload.issue ?? "Codex did not confirm the model change.")
        }
    })

    public static let testValue = Self(binding: { _, _ in nil }, bindingAtLaunch: { _, _ in nil }, submit: { _, _, _, _ in
        throw AgentWorkflowError("Native Chat submission is not configured.")
    }, rename: { _, _, _, _, _, _ in
        .unsupported(reason: "Native session renaming is not configured.")
    }, readModels: { _, _, _, _ in
        nil
    }, setModel: { _, _, _, _, _, _ in
        .unsupported(reason: "Native model switching is not configured.")
    })
}

private actor CodexNativeChatBindingReader {
    static let shared = CodexNativeChatBindingReader()
    func read(_ pid: Int32, _ runtimeID: String) -> CodexNativeChatBinding? {
        CodexNativeChatBinding.read(processID: pid, runtimeID: runtimeID)
    }
}

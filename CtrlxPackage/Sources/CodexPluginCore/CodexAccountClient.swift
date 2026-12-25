import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation
#if os(macOS)
    import Darwin
#endif

@DependencyClient
struct CodexAccountClient: Sendable {
    var read: @Sendable (_ command: String, _ configRoot: String?) async throws -> CodexAccountReply
    var checkResume: @Sendable (_ command: LaunchCommand, _ directory: String) async throws -> Void
}

struct CodexAccountReply: Sendable {
    var account: Data
    var limits: Data?
    /// Post-limits `account/read` confirmation used to detect keyring-mode
    /// account switches occurring between `account/read` and `account/rateLimits/read`.
    var confirmedAccount: Data?

    init(account: Data, limits: Data?, confirmedAccount: Data? = nil) {
        self.account = account
        self.limits = limits
        self.confirmedAccount = confirmedAccount
    }
}

extension CodexAccountClient: DependencyKey {
    static let liveValue = Self(read: { command, configRoot in
        #if os(macOS)
            return try await CodexAppServerProcess().run(command: command, configRoot: configRoot) { server, input in
                let account: Data
                var nextID = 3
                do {
                    account = try await server.request(2, method: "account/read", params: ["refreshToken": false], input: input)
                } catch CodexAccountError.workspaceRouting {
                    account = try await server.request(3, method: "account/read", params: ["refreshToken": false], input: input)
                    nextID = 4
                }
                let parsed = try JSONDecoder().decode(CodexAccountParser.AccountResponse.self, from: account)
                let limits: Data?
                let confirmedAccount: Data?
                if parsed.account?.type == "chatgpt" {
                    limits = try await server.request(nextID, method: "account/rateLimits/read", params: [:], input: input)
                    // Re-read account identity after reading limits so keyring-mode
                    // switches between RPC #2 and #3 cannot pair email A with limits B.
                    do {
                        confirmedAccount = try await server.request(
                            nextID + 1,
                            method: "account/read",
                            params: ["refreshToken": false],
                            input: input
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        confirmedAccount = nil
                    }
                } else {
                    limits = nil
                    confirmedAccount = nil
                }
                return CodexAccountReply(account: account, limits: limits, confirmedAccount: confirmedAccount)
            }
        #else
            throw CodexAccountError.unavailable
        #endif
    }, checkResume: { command, directory in
        #if os(macOS)
            try await CodexAppServerProcess().run(
                command: command.command, configRoot: nil,
                arguments: command.args, directory: directory, environment: command.env
            ) { server, input in
                do {
                    _ = try await server.request(2, method: "account/read", params: ["refreshToken": false], input: input)
                } catch CodexAccountError.workspaceRouting {
                    _ = try await server.request(3, method: "account/read", params: ["refreshToken": false], input: input)
                }
            }
        #else
            throw CodexAccountError.unavailable
        #endif
    })
}

enum CodexAccountError: Error, LocalizedError, Equatable {
    case unavailable
    case invalidResponse
    case timeout
    case workspaceRouting
    case identityChanged
    var errorDescription: String? {
        switch self {
        case .unavailable: "Codex account information is unavailable. Check CLI sign-in and version."
        case .invalidResponse: "Codex returned an unsupported account response."
        case .timeout: "Codex account lookup timed out."
        case .workspaceRouting: "Codex could not load ChatGPT workspace routing."
        case .identityChanged: "Codex account changed while refreshing quotas."
        }
    }
}

public struct CodexForkRequest: Sendable, Equatable {
    public let command: String
    public let targetConfigRoot: String
    public let sourceSessionID: String
    public let sourceRolloutPath: String
    public let projectPath: String
    public let model: String?
    public let effort: String?

    public init(
        command: String,
        targetConfigRoot: String,
        sourceSessionID: String,
        sourceRolloutPath: String,
        projectPath: String,
        model: String? = nil,
        effort: String? = nil
    ) {
        self.command = command
        self.targetConfigRoot = targetConfigRoot
        self.sourceSessionID = sourceSessionID
        self.sourceRolloutPath = sourceRolloutPath
        self.projectPath = projectPath
        self.model = model
        self.effort = effort
    }
}

public enum CodexCrossAccountForkError: Error, Sendable, Equatable {
    case unsupportedExperimentalFork(String)
    case modelIncompatible(String)
    case rpcFailed(code: Int?, message: String)
    case outcomeUnknown(String)
}

struct CodexRPCError: Error, Sendable, Equatable {
    let code: Int?
    let message: String
}

private final class CodexDispatchFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var dispatched = false

    func markDispatched() {
        lock.withLock { dispatched = true }
    }

    var isDispatched: Bool {
        lock.withLock { dispatched }
    }
}

@DependencyClient
struct CodexForkClient: Sendable {
    var forkThread: @Sendable (_ request: CodexForkRequest) async throws -> String
}

extension CodexForkClient: DependencyKey {
    static let liveValue = Self(forkThread: { request in
        #if os(macOS)
            let dispatchFlag = CodexDispatchFlag()
            do {
                let data: Data = try await CodexAppServerProcess().run(
                    command: request.command,
                    configRoot: request.targetConfigRoot,
                    directory: request.projectPath,
                    experimentalAPI: true,
                    maxLineBytes: 64 * 1_024 * 1_024
                ) { server, input in
                    var params: [String: Any] = [
                        "threadId": request.sourceSessionID,
                        "path": request.sourceRolloutPath,
                        "cwd": request.projectPath,
                        "modelProvider": "openai",
                    ]
                    if let model = request.model, !model.isEmpty {
                        params["model"] = model
                    }
                    if let effort = request.effort, !effort.isEmpty {
                        params["config"] = ["model_reasoning_effort": effort]
                    }
                    return try await server.requestPreservingRPCError(
                        2,
                        method: "thread/fork",
                        params: params,
                        input: input,
                        onDispatched: { dispatchFlag.markDispatched() }
                    )
                }
                guard
                    let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let thread = object["thread"] as? [String: Any],
                    let newID = thread["id"] as? String,
                    UUID(uuidString: newID) != nil,
                    newID.lowercased() != request.sourceSessionID.lowercased() else {
                    throw CodexCrossAccountForkError.outcomeUnknown(
                        "Codex returned an unreadable reply after dispatching thread/fork. Check the target account's sessions before retrying."
                    )
                }
                return newID
            } catch let error as CodexCrossAccountForkError {
                throw error
            } catch let error as CodexRPCError {
                throw Self.classifyRPCError(error, requestedModel: request.model, requestedEffort: request.effort)
            } catch let error as CodexAccountError {
                if dispatchFlag.isDispatched {
                    let reason = error == .timeout
                        ? "timed out waiting for a reply"
                        : "lost the connection or returned an invalid reply"
                    throw CodexCrossAccountForkError.outcomeUnknown(
                        "Codex cross-account Fork \(reason) after dispatching thread/fork. Because the target account may already have created a new session, CtrlX will not duplicate it automatically. Check the target account's sessions before starting a new Fork."
                    )
                }
                throw CodexCrossAccountForkError.rpcFailed(code: nil, message: error.localizedDescription)
            } catch is CancellationError {
                if dispatchFlag.isDispatched {
                    throw CodexCrossAccountForkError.outcomeUnknown(
                        "Codex cross-account Fork was cancelled after dispatching thread/fork. Check the target account's sessions before starting a new Fork."
                    )
                }
                throw CancellationError()
            } catch {
                if dispatchFlag.isDispatched {
                    throw CodexCrossAccountForkError.outcomeUnknown(
                        "Codex cross-account Fork failed after dispatching thread/fork (\(error.localizedDescription)). Check the target account's sessions before starting a new Fork."
                    )
                }
                throw CodexCrossAccountForkError.rpcFailed(code: nil, message: error.localizedDescription)
            }
        #else
            throw CodexCrossAccountForkError.unsupportedExperimentalFork("Cross-account Codex Fork is only supported on macOS.")
        #endif
    })

    static func classifyRPCError(
        _ error: CodexRPCError,
        requestedModel: String?,
        requestedEffort: String?
    ) -> CodexCrossAccountForkError {
        let lower = error.message.lowercased()
        if error.code == -32_601
            || lower.contains("experimentalapi")
            || lower.contains("thread/fork.path")
            || lower.contains("method not found")
            || (lower.contains("unknown field") && lower.contains("path"))
            || (lower.contains("unsupported") && (lower.contains("experimental") || lower.contains("thread/fork"))) {
            return .unsupportedExperimentalFork(error.message)
        }
        let hasModelOrEffort = (requestedModel?.isEmpty == false) || (requestedEffort?.isEmpty == false)
        let mentionsProviderOnly = (lower.contains("model_provider") || lower.contains("model provider"))
            && !lower.contains("reasoning")
            && !lower.contains("effort")
            && !lower.contains("unknown model")
            && !lower.contains("invalid model")
            && !lower.contains("unsupported model")
            && !lower.contains("model not found")
        if hasModelOrEffort,
           !mentionsProviderOnly,
           lower.contains("model") || lower.contains("reasoning") || lower.contains("effort") {
            return .modelIncompatible(error.message)
        }
        return .rpcFailed(code: error.code, message: error.message)
    }
}

#if os(macOS)
    /// A short-lived native configuration/account exchange (or explicit `thread/fork`
    /// when `experimentalAPI: true` is opted in by cross-account native Fork).
    actor CodexAppServerProcess {
        private var buffer = Data()
        private var iterator: AsyncThrowingStream<Data, Error>.Iterator?
        private var maxLineBytes = 1_048_576

        func run<Output: Sendable>(
            command: String,
            configRoot: String?,
            arguments: [String] = [],
            directory: String? = nil,
            environment: [String: String]? = nil,
            experimentalAPI: Bool = false,
            maxLineBytes: Int = 1_048_576,
            exchange: @escaping @Sendable (isolated CodexAppServerProcess, FileHandle) async throws -> Output
        ) async throws -> Output {
            let process = Process()
            let input = Pipe()
            // A closed child stdin must throw EPIPE instead of terminating the Host.
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [command, "app-server", "--stdio"] + arguments
            process.currentDirectoryURL = directory.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
            if let environment {
                process.environment = environment
            } else {
                @Dependency(LoginShellPath.self) var loginShellPath
                var inherited = ProcessInfo.processInfo.environment
                inherited["PATH"] = ProcessRunner.effectivePath(resolved: loginShellPath.resolve(), inherited: inherited["PATH"])
                // Scrub host API key environment variables so subscription quota
                // lookups always reflect the target CODEX_HOME login state.
                inherited.removeValue(forKey: "OPENAI_API_KEY")
                inherited.removeValue(forKey: "OPENAI_BASE_URL")
                inherited.removeValue(forKey: "CODEX_API_KEY")
                if let configRoot {
                    inherited["CODEX_HOME"] = configRoot
                } else {
                    inherited.removeValue(forKey: "CODEX_HOME")
                }
                process.environment = inherited
            }
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice

            let bufferingPolicy: AsyncThrowingStream<Data, Error>.Continuation.BufferingPolicy =
                maxLineBytes > 1_048_576 ? .unbounded : .bufferingOldest(64)
            let stream = AsyncThrowingStream<Data, Error>(bufferingPolicy: bufferingPolicy) { continuation in
                output.fileHandleForReading.readabilityHandler = { handle in
                    let bytes = handle.availableData
                    if bytes.isEmpty {
                        handle.readabilityHandler = nil
                        continuation.finish()
                    } else if case .dropped = continuation.yield(bytes) {
                        continuation.finish(throwing: CodexAccountError.invalidResponse)
                    }
                }
                continuation.onTermination = { _ in output.fileHandleForReading.readabilityHandler = nil }
            }
            self.maxLineBytes = maxLineBytes
            iterator = stream.makeAsyncIterator()
            let exit = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            // Register before launch so even an immediate exit is retained.
            process.terminationHandler = { _ in
                exit.continuation.yield(())
                exit.continuation.finish()
            }
            defer {
                output.fileHandleForReading.readabilityHandler = nil
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
                process.terminationHandler = nil
                exit.continuation.finish()
                try? input.fileHandleForWriting.close()
                try? output.fileHandleForReading.close()
                iterator = nil
            }
            try process.run()
            try input.fileHandleForReading.close()
            try output.fileHandleForWriting.close()

            @Dependency(\.continuousClock) var clock
            return try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Output.self) { group in
                    group.addTask {
                        let result: Result<Output, Error>
                        do {
                            try await self.initialize(input.fileHandleForWriting, experimentalAPI: experimentalAPI)
                            result = try .success(await exchange(self, input.fileHandleForWriting))
                        } catch { result = .failure(error) }
                        if process.isRunning {
                            kill(process.processIdentifier, SIGKILL)
                        }
                        // Cleanup is part of the same deadline, not a blocking defer.
                        var exited = exit.stream.makeAsyncIterator()
                        _ = await exited.next()
                        try Task.checkCancellation()
                        return try result.get()
                    }
                    group.addTask { [clock] in
                        try await clock.sleep(for: .seconds(30))
                        if process.isRunning {
                            kill(process.processIdentifier, SIGKILL)
                        }
                        throw CodexAccountError.timeout
                    }
                    defer { group.cancelAll() }
                    guard let value = try await group.next() else { throw CodexAccountError.unavailable }
                    return value
                }
            } onCancel: {
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
        }

        private func initialize(_ input: FileHandle, experimentalAPI: Bool) async throws {
            var params: [String: Any] = [
                "clientInfo": ["name": experimentalAPI ? "ctrlx_fork" : "ctrlx_dashboard", "version": "1"],
            ]
            if experimentalAPI {
                params["capabilities"] = ["experimentalApi": true]
                _ = try await requestPreservingRPCError(1, method: "initialize", params: params, input: input)
            } else {
                _ = try await request(1, method: "initialize", params: params, input: input)
            }
            try write(["method": "initialized"], to: input)
        }

        private func write(_ value: [String: Any], to handle: FileHandle) throws {
            var bytes = try JSONSerialization.data(withJSONObject: value)
            bytes.append(10)
            try handle.write(contentsOf: bytes)
        }

        func request(_ id: Int, method: String, params: [String: Any], input: FileHandle) async throws -> Data {
            try await performRequest(id, method: method, params: params, input: input, preserveRPCErrors: false, onDispatched: nil)
        }

        func requestPreservingRPCError(
            _ id: Int,
            method: String,
            params: [String: Any],
            input: FileHandle,
            onDispatched: (@Sendable () -> Void)? = nil
        ) async throws -> Data {
            try await performRequest(id, method: method, params: params, input: input, preserveRPCErrors: true, onDispatched: onDispatched)
        }

        private func performRequest(
            _ id: Int,
            method: String,
            params: [String: Any],
            input: FileHandle,
            preserveRPCErrors: Bool,
            onDispatched: (@Sendable () -> Void)?
        ) async throws -> Data {
            try write(["id": id, "method": method, "params": params], to: input)
            onDispatched?()
            while true {
                while let newline = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    guard let message = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    guard message["id"] as? Int == id else { continue }
                    if let error = message["error"] as? [String: Any] {
                        let code = error["code"] as? Int
                        let text = (error["message"] as? String) ?? "Unknown Codex app-server error."
                        if !preserveRPCErrors,
                           method == "account/read",
                           code == -32_603,
                           text.contains("workspace routing discovery") {
                            throw CodexAccountError.workspaceRouting
                        }
                        if preserveRPCErrors {
                            throw CodexRPCError(code: code, message: text)
                        }
                        throw CodexAccountError.unavailable
                    }
                    guard let result = message["result"] else { throw CodexAccountError.unavailable }
                    guard JSONSerialization.isValidJSONObject(result) else { throw CodexAccountError.invalidResponse }
                    return try JSONSerialization.data(withJSONObject: result)
                }
                guard var reader = iterator else { throw CodexAccountError.unavailable }
                let next = try await reader.next(isolation: self)
                iterator = reader
                guard let next else { throw CodexAccountError.unavailable }
                buffer.append(next)
                guard buffer.count <= maxLineBytes else { throw CodexAccountError.invalidResponse }
            }
        }
    }
#endif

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

#if os(macOS)
    /// A short-lived native configuration/account exchange; never creates a thread or turn.
    actor CodexAppServerProcess {
        private var buffer = Data()
        private var iterator: AsyncThrowingStream<Data, Error>.Iterator?

        func run<Output: Sendable>(
            command: String,
            configRoot: String?,
            arguments: [String] = [],
            directory: String? = nil,
            environment: [String: String]? = nil,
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

            let stream = AsyncThrowingStream<Data, Error>(bufferingPolicy: .bufferingOldest(64)) { continuation in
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
                            try await self.initialize(input.fileHandleForWriting)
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

        private func initialize(_ input: FileHandle) async throws {
            _ = try await request(1, method: "initialize", params: ["clientInfo": ["name": "ctrlx_dashboard", "version": "1"]], input: input)
            try write(["method": "initialized"], to: input)
        }

        private func write(_ value: [String: Any], to handle: FileHandle) throws {
            var bytes = try JSONSerialization.data(withJSONObject: value)
            bytes.append(10)
            try handle.write(contentsOf: bytes)
        }

        func request(_ id: Int, method: String, params: [String: Any], input: FileHandle) async throws -> Data {
            try write(["id": id, "method": method, "params": params], to: input)
            while true {
                while let newline = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    guard let message = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    guard message["id"] as? Int == id else { continue }
                    if
                        method == "account/read", let error = message["error"] as? [String: Any],
                        error["code"] as? Int == -32_603,
                        (error["message"] as? String)?.contains("workspace routing discovery") == true {
                        throw CodexAccountError.workspaceRouting
                    }
                    guard let result = message["result"], message["error"] == nil else { throw CodexAccountError.unavailable }
                    return try JSONSerialization.data(withJSONObject: result)
                }
                guard var reader = iterator else { throw CodexAccountError.unavailable }
                let next = try await reader.next(isolation: self)
                iterator = reader
                guard let next else { throw CodexAccountError.unavailable }
                buffer.append(next)
                guard buffer.count <= 1_048_576 else { throw CodexAccountError.invalidResponse }
            }
        }
    }
#endif

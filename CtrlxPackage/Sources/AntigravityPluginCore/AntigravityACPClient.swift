import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation
#if os(macOS)
    import Darwin
#endif

@DependencyClient
struct AntigravityACPClient: Sendable {
    /// Task-local environment injected by `AntigravityFork` so managed accounts
    /// pass scrubbed `--gemini_dir` + `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`
    /// without breaking unit tests that stub `AntigravityACPClient.fork`.
    @TaskLocal static var environmentOverride: [String: String]?
    var fork: @Sendable (_ command: String, _ root: String, _ sessionID: String, _ directory: String) async throws -> String
}

extension AntigravityACPClient: DependencyKey {
    static let liveValue = Self(
        fork: { command, root, sessionID, directory in
            try await liveFork(
                command: command,
                root: root,
                sessionID: sessionID,
                directory: directory,
                environment: AntigravityACPClient.environmentOverride
            )
        }
    )

    private static func liveFork(
        command: String,
        root: String,
        sessionID: String,
        directory: String,
        environment: [String: String]?
    ) async throws -> String {
        #if os(macOS)
            return try await AntigravityACPProcess().run(
                command: command,
                configRoot: root,
                directory: directory,
                environment: environment
            ) { server, input in
                let data: Data
                do {
                    data = try await server.request(2, method: "session/fork", params: ["sessionId": sessionID, "cwd": directory], input: input)
                } catch AntigravityACPError.unavailable {
                    throw AntigravityACPError.outcomeUnknown("Antigravity disconnected after receiving session/fork. Check saved conversations before trying again.")
                }
                struct Reply: Decodable { let sessionId: String }
                guard
                    let child = try? JSONDecoder().decode(Reply.self, from: data).sessionId,
                    UUID(uuidString: child) != nil,
                    child.lowercased() != sessionID.lowercased() else {
                    throw AntigravityACPError.outcomeUnknown("Antigravity returned an unrecognized Fork response after session/fork was sent. Check saved conversations before trying again.")
                }
                return child
            }
        #else
            throw AntigravityACPError.unavailable
        #endif
    }
}

enum AntigravityACPError: Error, LocalizedError {
    case unavailable
    case invalidResponse
    case timeout
    case outcomeUnknown(String)
    case serverError(String)
    var errorDescription: String? {
        switch self {
        case .unavailable: "Antigravity native Fork is unavailable. Check CLI sign-in and use supported agy 1.5.26+ or 1.6.x."
        case .invalidResponse: "Antigravity returned an invalid Fork response."
        case .timeout: "Antigravity native Fork timed out. Check its saved conversations before trying again."
        case let .outcomeUnknown(message): message
        case let .serverError(message): "Antigravity native Fork failed: \(message)"
        }
    }
}

#if os(macOS)
    /// A short-lived native configuration/account exchange; never creates a thread or turn.
    actor AntigravityACPProcess {
        private var buffer = Data()
        private var iterator: AsyncThrowingStream<Data, Error>.Iterator?

        func run<Output: Sendable>(
            command: String,
            configRoot: String,
            arguments: [String] = [],
            directory: String? = nil,
            environment: [String: String]? = nil,
            exchange: @escaping @Sendable (isolated AntigravityACPProcess, FileHandle) async throws -> Output
        ) async throws -> Output {
            let process = Process()
            let input = Pipe()
            // A closed child stdin must throw EPIPE instead of terminating the Host.
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [command, "acp", "--disable-telemetry", "--gemini-dir", configRoot] + arguments
            process.currentDirectoryURL = directory.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
            if let environment {
                process.environment = environment
            } else {
                @Dependency(LoginShellPath.self) var loginShellPath
                var inherited = ProcessInfo.processInfo.environment
                inherited["PATH"] = ProcessRunner.effectivePath(resolved: loginShellPath.resolve(), inherited: inherited["PATH"])
                inherited["TMUX_PANE"] = ""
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
                        continuation.finish(throwing: AntigravityACPError.invalidResponse)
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
                    Self.stop(process)
                }
                process.terminationHandler = nil
                exit.continuation.finish()
                try? input.fileHandleForWriting.close()
                try? output.fileHandleForReading.close()
                iterator = nil
            }
            try Task.checkCancellation()
            try process.run()
            let pid = process.processIdentifier
            let ownsGroup = getpgid(pid) == pid
            defer {
                if ownsGroup {
                    kill(-pid, SIGKILL)
                }
            }
            try input.fileHandleForReading.close()
            try output.fileHandleForWriting.close()

            @Dependency(\.continuousClock) var clock
            return try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Output.self) { group in
                    group.addTask {
                        let result: Result<Output, Error>
                        do {
                            try await self.initialize(input.fileHandleForWriting)
                            try Task.checkCancellation()
                            result = try .success(await exchange(self, input.fileHandleForWriting))
                        } catch { result = .failure(error) }
                        try? input.fileHandleForWriting.close()
                        // Cleanup is part of the same deadline, not a blocking defer.
                        var exited = exit.stream.makeAsyncIterator()
                        _ = await exited.next()
                        try Task.checkCancellation()
                        return try result.get()
                    }
                    group.addTask { [clock] in
                        try await clock.sleep(for: .seconds(20))
                        if process.isRunning {
                            Self.stop(process)
                        }
                        throw AntigravityACPError.timeout
                    }
                    defer { group.cancelAll() }
                    guard let value = try await group.next() else { throw AntigravityACPError.unavailable }
                    return value
                }
            } onCancel: {
                if process.isRunning {
                    Self.stop(process)
                }
            }
        }

        private nonisolated static func stop(_ process: Process) {
            let pid = process.processIdentifier
            // Foundation gives these owned children a private process group.
            // Never signal the caller's group when a launcher behaves differently.
            kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
        }

        private func initialize(_ input: FileHandle) async throws {
            let result = try await request(1, method: "initialize", params: ["protocolVersion": 1, "clientInfo": ["name": "ctrlx", "version": "1"], "clientCapabilities": [:]], input: input)
            guard
                let object = try JSONSerialization.jsonObject(with: result) as? [String: Any], object["protocolVersion"] as? Int == 1,
                let capabilities = object["agentCapabilities"] as? [String: Any],
                let sessions = capabilities["sessionCapabilities"] as? [String: Any], sessions["fork"] != nil else { throw AntigravityACPError.unavailable }
        }

        private func write(_ value: [String: Any], to handle: FileHandle) throws {
            var bytes = try JSONSerialization.data(withJSONObject: value)
            bytes.append(10)
            try handle.write(contentsOf: bytes)
        }

        func request(_ id: Int, method: String, params: [String: Any], input: FileHandle) async throws -> Data {
            try Task.checkCancellation()
            try write(["jsonrpc": "2.0", "id": id, "method": method, "params": params], to: input)
            while true {
                while let newline = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    guard let message = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    guard message["id"] as? Int == id else { continue }
                    if let error = message["error"] as? [String: Any] {
                        let detail = (error["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let detail, !detail.isEmpty {
                            throw AntigravityACPError.serverError(detail)
                        }
                        throw AntigravityACPError.unavailable
                    }
                    guard let result = message["result"] else { throw AntigravityACPError.invalidResponse }
                    guard JSONSerialization.isValidJSONObject(result) else { throw AntigravityACPError.invalidResponse }
                    return try JSONSerialization.data(withJSONObject: result)
                }
                guard var reader = iterator else { throw AntigravityACPError.unavailable }
                let next = try await reader.next(isolation: self)
                iterator = reader
                guard let next else { throw AntigravityACPError.unavailable }
                buffer.append(next)
                guard buffer.count <= 1_048_576 else { throw AntigravityACPError.invalidResponse }
            }
        }
    }
#endif

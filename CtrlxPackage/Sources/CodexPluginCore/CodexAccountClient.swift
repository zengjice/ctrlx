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
    public let sourceConfigRoot: String?
    public let sourceSessionID: String
    public let sourceRolloutPath: String
    public let projectPath: String
    public let model: String?
    public let effort: String?

    public init(
        command: String,
        targetConfigRoot: String,
        sourceConfigRoot: String? = nil,
        sourceSessionID: String,
        sourceRolloutPath: String,
        projectPath: String,
        model: String? = nil,
        effort: String? = nil
    ) {
        self.command = command
        self.targetConfigRoot = targetConfigRoot
        self.sourceConfigRoot = sourceConfigRoot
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
            let materialized: CodexPaginatedRolloutMaterializer.MaterializedRollout?
            do {
                materialized = try CodexPaginatedRolloutMaterializer.materializeIfPaginated(
                    rolloutPath: request.sourceRolloutPath,
                    sourceConfigRoot: request.sourceConfigRoot
                )
            } catch let error as CodexCrossAccountForkError {
                throw error
            } catch {
                throw CodexCrossAccountForkError.rpcFailed(code: nil, message: error.localizedDescription)
            }
            defer { materialized?.cleanup() }
            let effectiveRolloutPath = materialized?.filePath ?? request.sourceRolloutPath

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
                        "path": effectiveRolloutPath,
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

/// Flattens Codex 0.180+ `history_mode: "paginated"` rollouts (including
/// delta-forked ancestor chains linked via `forked_from_id` and
/// `forked_from_ordinal_exclusive`) into a temporary self-contained `legacy`
/// rollout file so cross-account `thread/fork` with `path` succeeds without
/// Codex attempting to resolve the source `threadId` inside the target
/// `CODEX_HOME`.
enum CodexPaginatedRolloutMaterializer {
    struct MaterializedRollout: Sendable {
        let filePath: String
        let temporaryDirectoryURL: URL

        func cleanup() {
            try? FileManager.default.removeItem(at: temporaryDirectoryURL)
        }
    }

    private struct LineageSegment {
        let filePath: String
        let ordinalExclusiveLimit: UInt64?
        let isPaginated: Bool
    }

    private struct ParsedSessionMeta {
        let envelope: [String: Any]
        let payload: [String: Any]
        let isPaginated: Bool
        let threadID: String?
        let forkedFromID: String?
        let forkedFromOrdinalExclusive: UInt64?
    }

    private static let maxLineageDepth = 64

    /// Fast read-only preflight (reads only `session_meta` headers) so missing
    /// paginated ancestors fail before Worktree creation.
    static func validatePreflight(rolloutPath: String, sourceConfigRoot: String?) throws {
        guard let meta = try readFirstSessionMeta(atPath: rolloutPath), meta.isPaginated else {
            return
        }
        _ = try resolveLineage(leafPath: rolloutPath, leafMeta: meta, sourceConfigRoot: sourceConfigRoot)
    }

    /// Returns `nil` for legacy rollouts (zero overhead). For paginated rollouts,
    /// streams the full ancestor lineage into a private `0600` temporary legacy
    /// rollout file that the caller must clean up in `defer`.
    static func materializeIfPaginated(
        rolloutPath: String,
        sourceConfigRoot: String?
    ) throws -> MaterializedRollout? {
        guard let leafMeta = try readFirstSessionMeta(atPath: rolloutPath), leafMeta.isPaginated else {
            return nil
        }
        let segments = try resolveLineage(
            leafPath: rolloutPath,
            leafMeta: leafMeta,
            sourceConfigRoot: sourceConfigRoot
        )

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(
            "ctrlx-codex-fork-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        try fm.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        do {
            let fileName = URL(fileURLWithPath: rolloutPath).lastPathComponent
            let safeName = fileName.hasSuffix(".jsonl") ? fileName : "rollout-\(UUID().uuidString.lowercased()).jsonl"
            let outURL = tempDir.appendingPathComponent(safeName)
            guard fm.createFile(atPath: outURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CodexCrossAccountForkError.rpcFailed(
                    code: nil,
                    message: "Could not create temporary rollout file for cross-account Codex Fork."
                )
            }
            let outHandle = try FileHandle(forWritingTo: outURL)
            defer { try? outHandle.close() }

            // Line 0: leaf session_meta rewritten to self-contained legacy mode.
            var cleanedEnvelope = leafMeta.envelope
            cleanedEnvelope.removeValue(forKey: "ordinal")
            var cleanedPayload = leafMeta.payload
            cleanedPayload["history_mode"] = "legacy"
            cleanedPayload.removeValue(forKey: "forked_from_ordinal_exclusive")
            cleanedEnvelope["payload"] = cleanedPayload
            var headerBytes = try JSONSerialization.data(withJSONObject: cleanedEnvelope)
            headerBytes.append(0x0A)
            try outHandle.write(contentsOf: headerBytes)

            // Stream each segment's body records in chronological root-to-leaf order.
            for segment in segments {
                try streamSegmentBody(segment, into: outHandle)
            }
            return MaterializedRollout(filePath: outURL.path, temporaryDirectoryURL: tempDir)
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }

    private static func resolveLineage(
        leafPath: String,
        leafMeta: ParsedSessionMeta,
        sourceConfigRoot: String?
    ) throws -> [LineageSegment] {
        let inferredRoot = sourceConfigRoot ?? inferCodexRoot(fromRolloutPath: leafPath)
        var reversed: [LineageSegment] = []
        var visitedPaths: Set<String> = []
        var visitedIDs: Set<String> = []

        var currentPath = URL(fileURLWithPath: leafPath).resolvingSymlinksInPath().path
        var currentMeta = leafMeta
        var currentLimit: UInt64?

        for _ in 0..<maxLineageDepth {
            guard visitedPaths.insert(currentPath).inserted else {
                throw CodexCrossAccountForkError.rpcFailed(
                    code: nil,
                    message: "Detected a cyclic paginated Codex rollout lineage while preparing cross-account Fork."
                )
            }
            if let id = currentMeta.threadID?.lowercased(), !visitedIDs.insert(id).inserted {
                throw CodexCrossAccountForkError.rpcFailed(
                    code: nil,
                    message: "Detected a cyclic paginated Codex thread lineage ('\(id)') while preparing cross-account Fork."
                )
            }
            reversed.append(LineageSegment(
                filePath: currentPath,
                ordinalExclusiveLimit: currentLimit,
                isPaginated: currentMeta.isPaginated
            ))

            guard let parentBound = currentMeta.forkedFromOrdinalExclusive else {
                return reversed.reversed()
            }
            guard let parentID = currentMeta.forkedFromID, UUID(uuidString: parentID) != nil else {
                throw CodexCrossAccountForkError.rpcFailed(
                    code: nil,
                    message: "Paginated Codex rollout has a fork boundary without a valid forked_from_id."
                )
            }
            guard let root = inferredRoot else {
                throw CodexCrossAccountForkError.rpcFailed(
                    code: nil,
                    message: "Could not determine source Codex directory to locate ancestor rollout '\(parentID)'."
                )
            }
            let parentPath = try locateAncestorRollout(threadID: parentID, inSourceRoot: root)
            guard let parentMeta = try readFirstSessionMeta(atPath: parentPath) else {
                throw CodexCrossAccountForkError.rpcFailed(
                    code: nil,
                    message: "Ancestor Codex rollout '\(parentID)' does not start with valid session metadata."
                )
            }
            let nextLimit = currentLimit.map { min($0, parentBound) } ?? parentBound
            currentPath = parentPath
            currentMeta = parentMeta
            currentLimit = nextLimit
        }

        throw CodexCrossAccountForkError.rpcFailed(
            code: nil,
            message: "Paginated Codex rollout fork lineage exceeded maximum supported depth (\(maxLineageDepth))."
        )
    }

    private static func inferCodexRoot(fromRolloutPath rolloutPath: String) -> String? {
        let resolved = URL(fileURLWithPath: rolloutPath).resolvingSymlinksInPath().path
        for marker in ["/sessions/", "/archived_sessions/"] {
            if let range = resolved.range(of: marker, options: .backwards) {
                let prefix = String(resolved[..<range.lowerBound])
                if prefix.hasPrefix("/") {
                    return prefix
                }
            }
        }
        return nil
    }

    private static func locateAncestorRollout(threadID: String, inSourceRoot sourceRoot: String) throws -> String {
        let normalizedID = threadID.lowercased()
        let rootURL = URL(fileURLWithPath: sourceRoot).resolvingSymlinksInPath()
        let fm = FileManager.default
        var matches: Set<String> = []
        for subdir in ["sessions", "archived_sessions"] {
            let base = rootURL.appendingPathComponent(subdir).resolvingSymlinksInPath()
            guard base.path.hasPrefix(rootURL.path + "/") else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: base.path, isDirectory: &isDir), isDir.boolValue else { continue }
            guard let enumerator = fm.enumerator(
                at: base,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let url as URL in enumerator {
                guard url.lastPathComponent.lowercased().hasSuffix("-\(normalizedID).jsonl") else { continue }
                let resolved = url.resolvingSymlinksInPath()
                guard
                    resolved.path.hasPrefix(base.path + "/"),
                    (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                    continue
                }
                matches.insert(resolved.path)
            }
        }
        guard matches.count == 1, let match = matches.first else {
            let message = matches.isEmpty
                ? "Could not locate ancestor rollout for forked paginated Codex thread '\(threadID)' in the source Codex directory."
                : "Multiple ancestor rollouts matched forked paginated Codex thread '\(threadID)' in the source Codex directory."
            throw CodexCrossAccountForkError.rpcFailed(code: nil, message: message)
        }
        return match
    }

    private static func readFirstSessionMeta(atPath filePath: String) throws -> ParsedSessionMeta? {
        guard let handle = FileHandle(forReadingAtPath: filePath) else {
            return nil
        }
        defer { try? handle.close() }
        var buffer = Data()
        let chunkSize = 65_536
        var firstLine: Data?
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty {
                let trimmed = trimASCIIWhitespace(buffer)
                if !trimmed.isEmpty {
                    firstLine = trimmed
                }
                break
            }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let candidate = trimASCIIWhitespace(Data(buffer[..<nl]))
                buffer.removeSubrange(...nl)
                if !candidate.isEmpty {
                    firstLine = candidate
                    break
                }
            }
            if firstLine != nil {
                break
            }
            if buffer.count > 16 * 1_024 * 1_024 {
                throw CodexCrossAccountForkError.rpcFailed(
                    code: nil,
                    message: "Codex rollout header line exceeds maximum supported size."
                )
            }
        }
        guard
            let firstLine,
            let obj = try? JSONSerialization.jsonObject(with: firstLine) as? [String: Any],
            (obj["type"] as? String) == "session_meta",
            let payload = obj["payload"] as? [String: Any] else {
            return nil
        }
        let historyMode = payload["history_mode"] as? String
        let forkedOrdinal = nonNegativeUInt64(payload["forked_from_ordinal_exclusive"])
        let isPaginated = historyMode == "paginated" || forkedOrdinal != nil
        let threadID = (payload["id"] as? String) ?? (payload["session_id"] as? String)
        let forkedFromID = payload["forked_from_id"] as? String
        return ParsedSessionMeta(
            envelope: obj,
            payload: payload,
            isPaginated: isPaginated,
            threadID: threadID,
            forkedFromID: forkedFromID,
            forkedFromOrdinalExclusive: forkedOrdinal
        )
    }

    private static func streamSegmentBody(_ segment: LineageSegment, into outHandle: FileHandle) throws {
        guard let inHandle = FileHandle(forReadingAtPath: segment.filePath) else {
            throw CodexCrossAccountForkError.rpcFailed(
                code: nil,
                message: "Could not read source Codex rollout file at '\(segment.filePath)'."
            )
        }
        defer { try? inHandle.close() }

        var buffer = Data()
        let chunkSize = 65_536
        var sawFirstNonEmptyLine = false

        func processLine(_ rawLine: Data, isTrailingPartial: Bool) throws {
            let trimmed = trimASCIIWhitespace(rawLine)
            guard !trimmed.isEmpty else { return }
            if !sawFirstNonEmptyLine {
                sawFirstNonEmptyLine = true
                return // Skip segment's own line-0 session_meta.
            }
            try autoreleasepool {
                guard var obj = (try? JSONSerialization.jsonObject(with: trimmed)) as? [String: Any] else {
                    if isTrailingPartial {
                        return
                    }
                    throw CodexCrossAccountForkError.rpcFailed(
                        code: nil,
                        message: "Source Codex rollout contains a corrupted JSON record and could not be materialized."
                    )
                }
                if let limit = segment.ordinalExclusiveLimit {
                    if let ord = nonNegativeUInt64(obj["ordinal"]) {
                        if ord >= limit {
                            return
                        }
                    } else if segment.isPaginated {
                        throw CodexCrossAccountForkError.rpcFailed(
                            code: nil,
                            message: "Paginated Codex ancestor rollout record is missing its ordinal."
                        )
                    }
                }
                obj.removeValue(forKey: "ordinal")
                if (obj["type"] as? String) == "session_meta",
                   var payload = obj["payload"] as? [String: Any] {
                    payload["history_mode"] = "legacy"
                    payload.removeValue(forKey: "forked_from_ordinal_exclusive")
                    obj["payload"] = payload
                }
                var outBytes = try JSONSerialization.data(withJSONObject: obj)
                outBytes.append(0x0A)
                try outHandle.write(contentsOf: outBytes)
            }
        }

        while true {
            let chunk = try inHandle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty {
                if !buffer.isEmpty {
                    try processLine(buffer, isTrailingPartial: true)
                }
                break
            }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[..<nl])
                buffer.removeSubrange(...nl)
                try processLine(line, isTrailingPartial: false)
            }
        }
    }

    private static func nonNegativeUInt64(_ raw: Any?) -> UInt64? {
        guard let num = raw as? NSNumber else { return nil }
        #if canImport(CoreFoundation)
            if CFGetTypeID(num) == CFBooleanGetTypeID() || CFNumberIsFloatType(num) { return nil }
        #endif
        let signed = num.int64Value
        guard signed >= 0 else { return nil }
        return num.uint64Value
    }

    private static func trimASCIIWhitespace(_ data: Data) -> Data {
        var start = data.startIndex
        var end = data.endIndex
        while start < end, data[start] == 0x20 || data[start] == 0x09 || data[start] == 0x0D || data[start] == 0x0A {
            start = data.index(after: start)
        }
        while end > start {
            let prev = data.index(before: end)
            let byte = data[prev]
            if byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A {
                end = prev
            } else {
                break
            }
        }
        return start < end ? Data(data[start..<end]) : Data()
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

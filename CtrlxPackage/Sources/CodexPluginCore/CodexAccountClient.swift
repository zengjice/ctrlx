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

struct CodexRPCError: LocalizedError, Sendable, Equatable {
    let code: Int?
    let message: String

    var errorDescription: String? { message }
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
            let stagedPaginated: CodexPaginatedRolloutMaterializer.StagedClonedRollout?
            do {
                stagedPaginated = try CodexPaginatedRolloutMaterializer.stagePaginatedRolloutIfNeeded(request: request)
            } catch let error as CodexCrossAccountForkError {
                throw error
            } catch {
                throw CodexCrossAccountForkError.rpcFailed(code: nil, message: error.localizedDescription)
            }

            let stagedFastPath: (staged: CodexPaginatedRolloutMaterializer.StagedClonedRollout, isPaginated: Bool)?
            if let stagedPaginated {
                stagedFastPath = (stagedPaginated, true)
            } else {
                do {
                    if let nonPaginated = try CodexNonPaginatedRolloutCloner.stageIfEligible(request: request) {
                        stagedFastPath = (nonPaginated, false)
                    } else {
                        stagedFastPath = nil
                    }
                } catch let error as CodexCrossAccountForkError {
                    throw error
                } catch {
                    stagedFastPath = nil
                }
            }

            if let fast = stagedFastPath {
                let staged = fast.staged
                let isPaginated = fast.isPaginated
                var committedStaged = false
                defer {
                    if !committedStaged {
                        staged.discard()
                    }
                }
                // R5/R7: Verify authorization, persist write-ahead anti-duplicate guard, and
                // synchronously confirm authorization STILL holds BEFORE moving the staged
                // hidden temp file into its formal `rollout-...-<sessionID>.jsonl` path in
                // target `sessions/`. Any pre-commit failure discards `.tmp` cleanly with
                // zero formal rollout files created.
                try await AgentForkCopyTracker.current?.verifyBeforeMutatingCopy()
                try await AgentForkCopyTracker.current?.prepareForMutatingCopy()
                try AgentForkCopyTracker.current?.assertCopyStillAuthorizedSynchronously()
                let cloned: CodexPaginatedRolloutMaterializer.ClonedPaginatedRollout
                do {
                    cloned = try staged.commit()
                    committedStaged = true
                } catch {
                    if FileManager.default.fileExists(atPath: staged.finalPath) {
                        throw CodexCrossAccountForkError.outcomeUnknown(
                            "Codex cross-account Fork encountered an error (\(error.localizedDescription)) while publishing cloned session \(staged.sessionID), and the target rollout file exists on disk. Check the target account's sessions before retrying."
                        )
                    }
                    throw CodexCrossAccountForkError.rpcFailed(code: nil, message: error.localizedDescription)
                }
                struct ClonedResumeFailure: Error {
                    let rpcError: CodexRPCError
                    let deleteFailure: String?
                }
                struct PreCopyVerificationFailure: Error {
                    let underlying: any Error
                }

                func removeClonedRolloutIfPresent() -> String? {
                    if unlink(cloned.filePath) == 0 {
                        return nil
                    }
                    let code = errno
                    if code == ENOENT {
                        return nil
                    }
                    return String(cString: strerror(code))
                }

                func shouldFallbackToThreadFork(_ error: CodexRPCError) -> Bool {
                    guard !isPaginated else { return false }
                    // R06: Never treat model/effort rejection or arbitrary -32602 as an older CLI;
                    // fall back ONLY on explicit unsupported-capability errors.
                    if case .modelIncompatible = Self.classifyRPCError(
                        error,
                        requestedModel: request.model,
                        requestedEffort: request.effort
                    ) {
                        return false
                    }
                    if error.code == -32_601 {
                        return true
                    }
                    let lower = error.message.lowercased()
                    return lower.contains("excludeturns")
                        || lower.contains("exclude_turns")
                        || lower.contains("method not found")
                }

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
                            "threadId": cloned.sessionID,
                            "cwd": request.projectPath,
                            "modelProvider": "openai",
                            "excludeTurns": true,
                        ]
                        if let model = request.model, !model.isEmpty {
                            params["model"] = model
                        }
                        if let effort = request.effort, !effort.isEmpty {
                            params["config"] = ["model_reasoning_effort": effort]
                        }
                        // R5: Re-verify Workflow Room membership / delegation authorization AFTER
                        // app-server `initialize` and immediately before sending `thread/resume`.
                        // (Write-ahead anti-duplicate guard was already persisted prior to `staged.commit()`.)
                        do {
                            try await AgentForkCopyTracker.current?.verifyBeforeMutatingCopy()
                            try AgentForkCopyTracker.current?.assertCopyStillAuthorizedSynchronously()
                        } catch {
                            throw PreCopyVerificationFailure(underlying: error)
                        }
                        do {
                            return try await server.requestPreservingRPCError(
                                2,
                                method: "thread/resume",
                                params: params,
                                input: input,
                                onDispatched: { dispatchFlag.markDispatched() }
                            )
                        } catch let rpcError as CodexRPCError {
                            var deleteFailure: String?
                            do {
                                _ = try await server.requestPreservingRPCError(
                                    3,
                                    method: "thread/delete",
                                    params: ["threadId": cloned.sessionID],
                                    input: input
                                )
                            } catch {
                                deleteFailure = error.localizedDescription
                            }
                            throw ClonedResumeFailure(rpcError: rpcError, deleteFailure: deleteFailure)
                        }
                    }
                    guard
                        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                        let thread = object["thread"] as? [String: Any],
                        let resumedID = thread["id"] as? String,
                        resumedID.lowercased() == cloned.sessionID.lowercased() else {
                        throw CodexCrossAccountForkError.outcomeUnknown(
                            "Codex returned an unreadable reply after registering cloned session \(cloned.sessionID). Check the target account's sessions before retrying."
                        )
                    }
                    return cloned.sessionID
                } catch let failure as PreCopyVerificationFailure {
                    if let fileFailure = removeClonedRolloutIfPresent() {
                        throw CodexCrossAccountForkError.outcomeUnknown(
                            "Codex cross-account Fork was aborted before resuming (\(failure.underlying.localizedDescription)), and cleanup of cloned session \(cloned.sessionID) failed (\(fileFailure)). Check the target account's sessions before retrying."
                        )
                    }
                    throw failure.underlying
                } catch let failure as ClonedResumeFailure {
                    let fileFailure = removeClonedRolloutIfPresent()
                    // R06: Fall back to `thread/fork` ONLY when BOTH `thread/delete` and local
                    // rollout unlink succeeded; incomplete cleanup must return `.outcomeUnknown`.
                    if shouldFallbackToThreadFork(failure.rpcError),
                       failure.deleteFailure == nil,
                       fileFailure == nil {
                        // Older Codex CLI that does not support `thread/resume(excludeTurns: true)`:
                        // cloned thread & file were cleaned up completely; fall through to `thread/fork`.
                    } else {
                        let cleanupNotes = [
                            failure.deleteFailure.map { "thread/delete failed: \($0)" },
                            fileFailure.map { "rollout file removal failed: \($0)" },
                        ].compactMap { $0 }
                        if cleanupNotes.isEmpty {
                            throw Self.classifyRPCError(failure.rpcError, requestedModel: request.model, requestedEffort: request.effort)
                        }
                        throw CodexCrossAccountForkError.outcomeUnknown(
                            "Codex rejected the forked session (\(failure.rpcError.message)), and cleanup of cloned session \(cloned.sessionID) in the target account was incomplete (\(cleanupNotes.joined(separator: "; "))). Check the target account's sessions before retrying."
                        )
                    }
                } catch let error as CodexCrossAccountForkError {
                    if !dispatchFlag.isDispatched, let fileFailure = removeClonedRolloutIfPresent() {
                        throw CodexCrossAccountForkError.outcomeUnknown(
                            "Codex cross-account Fork failed before resuming, and cleanup of cloned session \(cloned.sessionID) failed (\(fileFailure)). Check the target account's sessions before retrying."
                        )
                    }
                    throw error
                } catch let error as CodexRPCError {
                    if let fileFailure = removeClonedRolloutIfPresent() {
                        throw CodexCrossAccountForkError.outcomeUnknown(
                            "Codex failed before resuming (\(error.message)), and cleanup of cloned session \(cloned.sessionID) failed (\(fileFailure)). Check the target account's sessions before retrying."
                        )
                    }
                    throw Self.classifyRPCError(error, requestedModel: request.model, requestedEffort: request.effort)
                } catch let error as CodexAccountError {
                    if dispatchFlag.isDispatched {
                        let reason = error == .timeout
                            ? "timed out waiting for a reply"
                            : "lost the connection or returned an invalid reply"
                        throw CodexCrossAccountForkError.outcomeUnknown(
                            "Codex cross-account Fork \(reason) after registering cloned session \(cloned.sessionID). Because the target account already received the cloned session, CtrlX will not duplicate it automatically. Check the target account's sessions before starting a new Fork."
                        )
                    }
                    if let fileFailure = removeClonedRolloutIfPresent() {
                        throw CodexCrossAccountForkError.outcomeUnknown(
                            "Codex cross-account Fork failed before resuming (\(error.localizedDescription)), and cleanup of cloned session \(cloned.sessionID) failed (\(fileFailure)). Check the target account's sessions before retrying."
                        )
                    }
                    throw CodexCrossAccountForkError.rpcFailed(code: nil, message: error.localizedDescription)
                } catch is CancellationError {
                    if dispatchFlag.isDispatched {
                        throw CodexCrossAccountForkError.outcomeUnknown(
                            "Codex cross-account Fork was cancelled after registering cloned session \(cloned.sessionID). Check the target account's sessions before starting a new Fork."
                        )
                    }
                    if let fileFailure = removeClonedRolloutIfPresent() {
                        throw CodexCrossAccountForkError.outcomeUnknown(
                            "Codex cross-account Fork was cancelled before resuming, and cleanup of cloned session \(cloned.sessionID) failed (\(fileFailure)). Check the target account's sessions before retrying."
                        )
                    }
                    throw CancellationError()
                } catch {
                    if dispatchFlag.isDispatched {
                        throw CodexCrossAccountForkError.outcomeUnknown(
                            "Codex cross-account Fork failed after registering cloned session \(cloned.sessionID) (\(error.localizedDescription)). Check the target account's sessions before starting a new Fork."
                        )
                    }
                    if let fileFailure = removeClonedRolloutIfPresent() {
                        throw CodexCrossAccountForkError.outcomeUnknown(
                            "Codex cross-account Fork failed before resuming (\(error.localizedDescription)), and cleanup of cloned session \(cloned.sessionID) failed (\(fileFailure)). Check the target account's sessions before retrying."
                        )
                    }
                    throw CodexCrossAccountForkError.rpcFailed(code: nil, message: error.localizedDescription)
                }
            }

            struct ForkPreCopyVerificationFailure: Error {
                let underlying: any Error
            }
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
                    // R5/R7: Re-verify Workflow Room membership / delegation authorization,
                    // persist write-ahead anti-duplicate guard, and synchronously confirm
                    // authorization still holds AFTER app-server `initialize` and immediately
                    // before sending `thread/fork` (covers direct & fallback paths).
                    do {
                        try await AgentForkCopyTracker.current?.verifyBeforeMutatingCopy()
                        try await AgentForkCopyTracker.current?.prepareForMutatingCopy()
                        try AgentForkCopyTracker.current?.assertCopyStillAuthorizedSynchronously()
                    } catch {
                        throw ForkPreCopyVerificationFailure(underlying: error)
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
            } catch let failure as ForkPreCopyVerificationFailure {
                throw failure.underlying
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
            || lower.contains("excludeturns")
            || lower.contains("method not found")
            || (lower.contains("unknown field") && (lower.contains("path") || lower.contains("excludeturns")))
            || (lower.contains("unsupported") && (lower.contains("experimental") || lower.contains("thread/fork") || lower.contains("thread/resume"))) {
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

/// Clones Codex 0.180+ `history_mode: "paginated"` rollouts (including
/// delta-forked ancestor chains linked via `forked_from_id` and
/// `forked_from_ordinal_exclusive`) into a self-contained native `paginated`
/// rollout in the target `CODEX_HOME`, preserving all `item_completed` UI
/// records, `response_item` model context, and turn timing metadata before
/// `thread/resume` indexes and projects the thread in the target store.
enum CodexPaginatedRolloutMaterializer {
    struct ClonedPaginatedRollout: Sendable {
        let sessionID: String
        let filePath: String
    }

    struct StagedClonedRollout: Sendable {
        let sessionID: String
        let tempPath: String
        let finalPath: String

        func commit() throws -> ClonedPaginatedRollout {
            try FileManager.default.moveItem(
                at: URL(fileURLWithPath: tempPath),
                to: URL(fileURLWithPath: finalPath)
            )
            return ClonedPaginatedRollout(sessionID: sessionID, filePath: finalPath)
        }

        func discard() {
            try? FileManager.default.removeItem(atPath: tempPath)
        }
    }

    private struct LineageSegment {
        let filePath: String
        let headerOrdinal: UInt64?
        let ordinalExclusiveLimit: UInt64?
        let isPaginated: Bool
    }

    private struct ResolvedLineage {
        let segments: [LineageSegment]
        let threadIDs: Set<String>
    }

    struct ParsedSessionMeta {
        let envelope: [String: Any]
        let payload: [String: Any]
        let isPaginated: Bool
        let headerOrdinal: UInt64?
        let threadID: String?
        let forkedFromID: String?
        let forkedFromOrdinalExclusive: UInt64?
    }

    private static let maxLineageDepth = 64

    /// Keys stripped from the cloned line-0 `session_meta.payload` so the new
    /// self-contained rollout never references source-account identity, external
    /// delta boundaries, or subagent window offsets.
    static let strippedSessionMetaPayloadKeys: [String] = [
        "forked_from_ordinal_exclusive",
        "creator_user_id",
        "creator_account_id",
        "history_base",
        "subagent_history_start_ordinal",
        "attached_thread",
        "window_id",
        "end_ordinal_exclusive",
        "end_byte_offset",
    ]

    /// Fast read-only preflight (reads only `session_meta` headers and verifies
    /// target sessions & date directory confinement) so missing/compressed
    /// ancestors, mismatched identities, or unsafe target paths fail before
    /// Worktree creation.
    static func validatePreflight(
        rolloutPath: String,
        sourceSessionID: String,
        sourceConfigRoot: String?,
        targetConfigRoot: String,
        now: Date = Date()
    ) throws {
        guard let meta = try readFirstSessionMeta(atPath: rolloutPath) else {
            return
        }
        let inferredSource = sourceConfigRoot ?? inferCodexRoot(fromRolloutPath: rolloutPath)
        if meta.isPaginated {
            _ = try validateTargetDayDirectoryBoundary(
                targetConfigRoot: targetConfigRoot,
                sourceConfigRoot: inferredSource,
                now: now
            )
            _ = try resolveLineage(
                leafPath: rolloutPath,
                leafSessionID: sourceSessionID,
                leafMeta: meta,
                sourceConfigRoot: inferredSource
            )
            return
        }
        // R07: Non-paginated rollouts eligible for fast stream cloning also write
        // into `<targetConfigRoot>/sessions/YYYY/MM/DD/`, so validate the boundary
        // before Worktree creation.
        if CodexNonPaginatedRolloutCloner.isEligibleForFastClone(
            rolloutPath: rolloutPath,
            sourceSessionID: sourceSessionID,
            meta: meta
        ) {
            _ = try validateTargetDayDirectoryBoundary(
                targetConfigRoot: targetConfigRoot,
                sourceConfigRoot: inferredSource,
                now: now
            )
        }
    }

    /// Returns `nil` for legacy rollouts (zero overhead). For paginated
    /// rollouts, atomically creates a self-contained `paginated` rollout in
    /// `<targetConfigRoot>/sessions/YYYY/MM/DD/rollout-...-<newID>.jsonl` with
    /// contiguous ordinals `0, 1, 2, ...` and rewritten `thread_id` references.
    static func clonePaginatedRolloutIfNeeded(
        request: CodexForkRequest,
        now: Date = Date()
    ) throws -> ClonedPaginatedRollout? {
        guard let staged = try stagePaginatedRolloutIfNeeded(request: request, now: now) else {
            return nil
        }
        var committed = false
        defer {
            if !committed {
                staged.discard()
            }
        }
        let cloned = try staged.commit()
        committed = true
        return cloned
    }

    /// Stages a self-contained `paginated` rollout into a hidden `.ctrlx-fork-*.tmp`
    /// file without exposing any formal `rollout-*.jsonl` until the caller commits
    /// after persisting any write-ahead anti-duplicate Fork guard (R7).
    static func stagePaginatedRolloutIfNeeded(
        request: CodexForkRequest,
        now: Date = Date()
    ) throws -> StagedClonedRollout? {
        guard let leafMeta = try readFirstSessionMeta(atPath: request.sourceRolloutPath), leafMeta.isPaginated else {
            return nil
        }
        let inferredSource = request.sourceConfigRoot ?? inferCodexRoot(fromRolloutPath: request.sourceRolloutPath)
        let targetPlan = try validateTargetDayDirectoryBoundary(
            targetConfigRoot: request.targetConfigRoot,
            sourceConfigRoot: inferredSource,
            now: now
        )
        let lineage = try resolveLineage(
            leafPath: request.sourceRolloutPath,
            leafSessionID: request.sourceSessionID,
            leafMeta: leafMeta,
            sourceConfigRoot: inferredSource
        )
        var lineageThreadIDs = lineage.threadIDs
        lineageThreadIDs.insert(request.sourceSessionID.lowercased())

        let fm = FileManager.default
        try fm.createDirectory(
            at: targetPlan.dayDirectoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let resolvedDayPath = targetPlan.dayDirectoryURL.resolvingSymlinksInPath().standardizedFileURL.path
        try assertPathInsideTargetRoot(
            resolvedDayPath,
            resolvedTargetRoot: targetPlan.resolvedTargetRoot,
            resolvedSourceRoot: targetPlan.resolvedSourceRoot
        )

        let newSessionID = generateUUIDv7(excluding: request.sourceSessionID)
        let fileName = "rollout-\(targetPlan.year)-\(targetPlan.month)-\(targetPlan.day)T\(targetPlan.hour)-\(targetPlan.minute)-\(targetPlan.second)-\(newSessionID).jsonl"
        let finalURL = URL(fileURLWithPath: resolvedDayPath, isDirectory: true).appendingPathComponent(fileName)
        let tempURL = URL(fileURLWithPath: resolvedDayPath, isDirectory: true)
            .appendingPathComponent(".ctrlx-fork-\(UUID().uuidString.lowercased()).tmp")

        let nowUTC = formatUTCISO8601(now)
        var staged = false
        defer {
            if !staged {
                try? fm.removeItem(at: tempURL)
            }
        }

        guard fm.createFile(atPath: tempURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CodexCrossAccountForkError.rpcFailed(
                code: nil,
                message: "Could not create target Codex rollout file for cross-account Fork."
            )
        }
        let outHandle = try FileHandle(forWritingTo: tempURL)
        do {
            // Line 0 (ordinal 0): self-contained paginated session_meta for target account.
            var headerEnvelope = leafMeta.envelope
            headerEnvelope["timestamp"] = nowUTC
            headerEnvelope["ordinal"] = UInt64(0)
            headerEnvelope["type"] = "session_meta"
            var headerPayload = leafMeta.payload
            headerPayload["id"] = newSessionID
            headerPayload["session_id"] = newSessionID
            headerPayload["forked_from_id"] = request.sourceSessionID
            headerPayload["timestamp"] = nowUTC
            headerPayload["cwd"] = request.projectPath
            headerPayload["model_provider"] = "openai"
            headerPayload["history_mode"] = "paginated"
            headerPayload["account_scoped"] = true
            for key in strippedSessionMetaPayloadKeys {
                headerPayload.removeValue(forKey: key)
            }
            headerEnvelope["payload"] = headerPayload
            var headerBytes = try JSONSerialization.data(
                withJSONObject: headerEnvelope,
                options: [.withoutEscapingSlashes]
            )
            headerBytes.append(0x0A)
            try outHandle.write(contentsOf: headerBytes)

            // Stream each segment's body records in chronological root-to-leaf order,
            // renumbering ordinals contiguously (1, 2, ...) and rewriting lineage thread IDs.
            var nextOrdinal: UInt64 = 1
            var writeBuffer = Data()
            writeBuffer.reserveCapacity(512 * 1_024)
            for segment in lineage.segments {
                try streamSegmentBody(
                    segment,
                    newSessionID: newSessionID,
                    lineageThreadIDs: lineageThreadIDs,
                    nextOrdinal: &nextOrdinal,
                    writeBuffer: &writeBuffer,
                    into: outHandle
                )
            }
            if !writeBuffer.isEmpty {
                try outHandle.write(contentsOf: writeBuffer)
                writeBuffer.removeAll(keepingCapacity: false)
            }
            try outHandle.synchronize()
            try outHandle.close()
        } catch {
            try? outHandle.close()
            throw error
        }

        staged = true
        return StagedClonedRollout(
            sessionID: newSessionID,
            tempPath: tempURL.path,
            finalPath: finalURL.path
        )
    }

    struct TargetDayDirectoryPlan {
        let resolvedTargetRoot: String
        let resolvedSourceRoot: String?
        let dayDirectoryURL: URL
        let year: String
        let month: String
        let day: String
        let hour: String
        let minute: String
        let second: String
    }

    static func verifySessionOwnership(
        meta: ParsedSessionMeta,
        expectedSessionID: String,
        role: String
    ) throws {
        let expected = expectedSessionID.lowercased()
        let id = (meta.payload["id"] as? String)?.lowercased()
        let sessionID = (meta.payload["session_id"] as? String)?.lowercased()
        guard let primary = id ?? sessionID, primary == expected else {
            throw CodexCrossAccountForkError.rpcFailed(
                code: nil,
                message: "Codex \(role) rollout metadata does not match expected session ID '\(expectedSessionID)'."
            )
        }
        if let id, let sessionID, id != sessionID {
            throw CodexCrossAccountForkError.rpcFailed(
                code: nil,
                message: "Codex \(role) rollout metadata has conflicting id and session_id fields."
            )
        }
    }

    static func validateTargetDayDirectoryBoundary(
        targetConfigRoot: String,
        sourceConfigRoot: String?,
        now: Date
    ) throws -> TargetDayDirectoryPlan {
        let resolvedTargetRoot = resolvePathAllowingMissingTail(targetConfigRoot)
        let resolvedSourceRoot = sourceConfigRoot.map(resolvePathAllowingMissingTail)
        if let resolvedSourceRoot, resolvedTargetRoot == resolvedSourceRoot {
            throw CodexCrossAccountForkError.rpcFailed(
                code: nil,
                message: "Target Codex sessions directory resolves to the source account directory."
            )
        }

        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        let year = String(format: "%04d", comps.year ?? 2026)
        let month = String(format: "%02d", comps.month ?? 1)
        let day = String(format: "%02d", comps.day ?? 1)
        let hour = String(format: "%02d", comps.hour ?? 0)
        let minute = String(format: "%02d", comps.minute ?? 0)
        let second = String(format: "%02d", comps.second ?? 0)

        var dirURL = URL(fileURLWithPath: resolvedTargetRoot, isDirectory: true)
        for component in ["sessions", year, month, day] {
            dirURL.appendPathComponent(component, isDirectory: true)
            let resolvedComponent = resolvePathAllowingMissingTail(dirURL.path)
            try assertPathInsideTargetRoot(
                resolvedComponent,
                resolvedTargetRoot: resolvedTargetRoot,
                resolvedSourceRoot: resolvedSourceRoot
            )
        }
        return TargetDayDirectoryPlan(
            resolvedTargetRoot: resolvedTargetRoot,
            resolvedSourceRoot: resolvedSourceRoot,
            dayDirectoryURL: dirURL,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
    }

    static func assertPathInsideTargetRoot(
        _ resolvedPath: String,
        resolvedTargetRoot: String,
        resolvedSourceRoot: String?
    ) throws {
        guard isStrictlyInside(resolvedPath, base: resolvedTargetRoot) else {
            throw CodexCrossAccountForkError.rpcFailed(
                code: nil,
                message: "Target Codex sessions directory resolved outside the target account directory."
            )
        }
        if let resolvedSourceRoot, isSameOrInside(resolvedPath, base: resolvedSourceRoot) {
            throw CodexCrossAccountForkError.rpcFailed(
                code: nil,
                message: "Target Codex sessions directory resolved into the source account directory."
            )
        }
    }

    private static func resolvePathAllowingMissingTail(_ path: String) -> String {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL
        var current = normalized
        var missing: [String] = []
        let fm = FileManager.default
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            missing.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath()
        for component in missing.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    private static func isStrictlyInside(_ path: String, base: String) -> Bool {
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return path.hasPrefix(prefix)
    }

    private static func isSameOrInside(_ path: String, base: String) -> Bool {
        path == base || isStrictlyInside(path, base: base)
    }

    private static func resolveLineage(
        leafPath: String,
        leafSessionID: String,
        leafMeta: ParsedSessionMeta,
        sourceConfigRoot: String?
    ) throws -> ResolvedLineage {
        try verifySessionOwnership(meta: leafMeta, expectedSessionID: leafSessionID, role: "source")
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
            if currentMeta.isPaginated {
                guard let headerOrdinal = currentMeta.headerOrdinal else {
                    throw CodexCrossAccountForkError.rpcFailed(
                        code: nil,
                        message: "Paginated Codex rollout header is missing its ordinal."
                    )
                }
                if let parentBound = currentMeta.forkedFromOrdinalExclusive {
                    guard headerOrdinal == parentBound else {
                        throw CodexCrossAccountForkError.rpcFailed(
                            code: nil,
                            message: "Paginated Codex rollout header ordinal (\(headerOrdinal)) does not match forked_from_ordinal_exclusive (\(parentBound))."
                        )
                    }
                } else {
                    guard headerOrdinal == 0 else {
                        throw CodexCrossAccountForkError.rpcFailed(
                            code: nil,
                            message: "Root paginated Codex rollout header must have ordinal 0 (got \(headerOrdinal))."
                        )
                    }
                }
            }
            reversed.append(LineageSegment(
                filePath: currentPath,
                headerOrdinal: currentMeta.headerOrdinal,
                ordinalExclusiveLimit: currentLimit,
                isPaginated: currentMeta.isPaginated
            ))

            guard let parentBound = currentMeta.forkedFromOrdinalExclusive else {
                return ResolvedLineage(segments: reversed.reversed(), threadIDs: visitedIDs)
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
            try verifySessionOwnership(meta: parentMeta, expectedSessionID: parentID, role: "ancestor")
            guard parentMeta.isPaginated else {
                throw CodexCrossAccountForkError.rpcFailed(
                    code: nil,
                    message: "Ancestor Codex rollout '\(parentID)' is not paginated and cannot satisfy fork boundary \(parentBound)."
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

    static func inferCodexRoot(fromRolloutPath rolloutPath: String) -> String? {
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
        var sawCompressedAncestor = false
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
                let lowerName = url.lastPathComponent.lowercased()
                let isPlainMatch = lowerName.hasSuffix("-\(normalizedID).jsonl")
                let isCompressedMatch = lowerName.hasSuffix("-\(normalizedID).jsonl.zst")
                guard isPlainMatch || isCompressedMatch else { continue }
                let resolved = url.resolvingSymlinksInPath()
                guard
                    resolved.path.hasPrefix(base.path + "/"),
                    (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                    continue
                }
                if isCompressedMatch {
                    sawCompressedAncestor = true
                } else {
                    matches.insert(resolved.path)
                }
            }
        }
        guard matches.count == 1, let match = matches.first else {
            let message: String
            if matches.isEmpty, sawCompressedAncestor {
                message = "Ancestor rollout for forked paginated Codex thread '\(threadID)' is compressed (.jsonl.zst) and cannot be cloned directly. Use Context Fork (--context) instead."
            } else if matches.isEmpty {
                message = "Could not locate ancestor rollout for forked paginated Codex thread '\(threadID)' in the source Codex directory."
            } else {
                message = "Multiple ancestor rollouts matched forked paginated Codex thread '\(threadID)' in the source Codex directory."
            }
            throw CodexCrossAccountForkError.rpcFailed(code: nil, message: message)
        }
        return match
    }

    static func readFirstSessionMeta(atPath filePath: String) throws -> ParsedSessionMeta? {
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
        let forkedOrdinal: UInt64?
        if let rawBoundary = payload["forked_from_ordinal_exclusive"], !(rawBoundary is NSNull) {
            guard let parsed = nonNegativeUInt64(rawBoundary) else {
                throw CodexCrossAccountForkError.rpcFailed(
                    code: nil,
                    message: "Paginated Codex rollout has an invalid forked_from_ordinal_exclusive boundary."
                )
            }
            forkedOrdinal = parsed
        } else {
            forkedOrdinal = nil
        }
        let headerOrdinal: UInt64?
        if let rawHeaderOrdinal = obj["ordinal"], !(rawHeaderOrdinal is NSNull) {
            guard let parsed = nonNegativeUInt64(rawHeaderOrdinal) else {
                throw CodexCrossAccountForkError.rpcFailed(
                    code: nil,
                    message: "Paginated Codex rollout header has an invalid ordinal."
                )
            }
            headerOrdinal = parsed
        } else {
            headerOrdinal = nil
        }
        let isPaginated = historyMode == "paginated" || forkedOrdinal != nil
        let threadID = (payload["id"] as? String) ?? (payload["session_id"] as? String)
        let forkedFromID = payload["forked_from_id"] as? String
        return ParsedSessionMeta(
            envelope: obj,
            payload: payload,
            isPaginated: isPaginated,
            headerOrdinal: headerOrdinal,
            threadID: threadID,
            forkedFromID: forkedFromID,
            forkedFromOrdinalExclusive: forkedOrdinal
        )
    }

    private static let rolloutImageMarkerBytes = Data("codex-rollout-image:".utf8)
    private static let unicodeEscapeMarkerBytes = Data(#"\u"#.utf8)
    private static let ordinalKeyBytes = Data("ordinal".utf8)
    private static let writeBufferFlushThreshold = 512 * 1_024

    /// Sound SIMD-accelerated byte prefilter before walking decoded `NSDictionary`
    /// graphs: under RFC 8259 §7, `@codex-rollout-image:` cannot exist in decoded
    /// JSON unless the raw line contains either literal `'@'` (0x40) or `'\\'`
    /// (0x5C, for `\uXXXX`), and specifically `codex-rollout-image:` or `\u`.
    static func rawLineMayContainExternalImageRef(_ rawLine: Data) -> Bool {
        let count = rawLine.count
        guard count > 0 else { return false }
        return rawLine.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            let hasAt = memchr(base, 0x40, count) != nil
            let hasBackslash = memchr(base, 0x5C, count) != nil
            guard hasAt || hasBackslash else { return false }
            if hasAt {
                let foundMarker = rolloutImageMarkerBytes.withUnsafeBytes { needle in
                    memmem(base, count, needle.baseAddress, rolloutImageMarkerBytes.count) != nil
                }
                if foundMarker { return true }
            }
            if hasBackslash {
                return unicodeEscapeMarkerBytes.withUnsafeBytes { needle in
                    memmem(base, count, needle.baseAddress, unicodeEscapeMarkerBytes.count) != nil
                }
            }
            return false
        }
    }

    /// Rewrites the top-level `"ordinal"` integer value directly in raw UTF-8
    /// JSON bytes without round-tripping through `JSONSerialization.data`.
    /// Returns `nil` for escaped keys, duplicate top-level `"ordinal"` keys, or
    /// any unexpected structure so the caller falls back to full serialization.
    private static func appendRewrittenTopLevelOrdinal(
        in trimmed: Data,
        from expectedOldOrdinal: UInt64,
        to newOrdinal: UInt64,
        into writeBuffer: inout Data
    ) -> Bool {
        let count = trimmed.count
        guard count >= 2 else { return false }
        let oldASCII = Array(String(expectedOldOrdinal).utf8)
        let matchRange: Range<Int>? = trimmed.withUnsafeBytes { raw -> Range<Int>? in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            guard bytes[0] == 0x7B else { return nil } // '{'

            func skipWhitespace(_ idx: inout Int) {
                while idx < count {
                    let b = bytes[idx]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                        idx += 1
                    } else {
                        break
                    }
                }
            }

            var depth = 0
            var i = 0
            var foundRange: Range<Int>?
            var expectKeyAtDepth1 = false

            while i < count {
                let b = bytes[i]
                if b == 0x22 { // '"'
                    let strStart = i + 1
                    i += 1
                    var hasEscape = false
                    while i < count {
                        let c = bytes[i]
                        if c == 0x5C { // '\'
                            hasEscape = true
                            i += 2
                            continue
                        }
                        if c == 0x22 {
                            break
                        }
                        i += 1
                    }
                    guard i < count else { return nil }
                    let strEnd = i
                    i += 1 // past closing '"'

                    if depth == 1, expectKeyAtDepth1 {
                        expectKeyAtDepth1 = false
                        // Top-level key with `\u` escapes might spell "ordinal".
                        if hasEscape {
                            return nil
                        }
                        let isOrdinalKey: Bool
                        if strEnd - strStart == ordinalKeyBytes.count {
                            isOrdinalKey = ordinalKeyBytes.withUnsafeBytes { keyRaw in
                                memcmp(bytes.advanced(by: strStart), keyRaw.baseAddress, ordinalKeyBytes.count) == 0
                            }
                        } else {
                            isOrdinalKey = false
                        }
                        if isOrdinalKey {
                            guard foundRange == nil else { return nil }
                            skipWhitespace(&i)
                            guard i < count, bytes[i] == 0x3A else { return nil } // ':'
                            i += 1
                            skipWhitespace(&i)
                            let valStart = i
                            while i < count, bytes[i] >= 0x30, bytes[i] <= 0x39 {
                                i += 1
                            }
                            let valEnd = i
                            guard valEnd - valStart == oldASCII.count else { return nil }
                            for k in 0..<oldASCII.count where bytes[valStart + k] != oldASCII[k] {
                                return nil
                            }
                            // A fractional or exponential suffix is invalid here.
                            if i < count {
                                let next = bytes[i]
                                guard next == 0x2C || next == 0x7D || next == 0x20 || next == 0x09 || next == 0x0A || next == 0x0D else {
                                    return nil
                                }
                            }
                            foundRange = valStart..<valEnd
                        }
                    }
                    continue
                }

                if b == 0x7B { // '{'
                    depth += 1
                    if depth == 1 {
                        expectKeyAtDepth1 = true
                    }
                } else if b == 0x7D { // '}'
                    depth -= 1
                    if depth < 0 { return nil }
                } else if b == 0x5B { // '['
                    depth += 1
                } else if b == 0x5D { // ']'
                    depth -= 1
                    if depth < 0 { return nil }
                } else if b == 0x2C, depth == 1 { // ','
                    expectKeyAtDepth1 = true
                }
                i += 1
            }
            return depth == 0 ? foundRange : nil
        }

        guard let range = matchRange else { return false }
        let start = trimmed.startIndex
        writeBuffer.append(trimmed[start..<trimmed.index(start, offsetBy: range.lowerBound)])
        writeBuffer.append(contentsOf: String(newOrdinal).utf8)
        writeBuffer.append(trimmed[trimmed.index(start, offsetBy: range.upperBound)..<trimmed.endIndex])
        writeBuffer.append(0x0A)
        return true
    }

    private static func streamSegmentBody(
        _ segment: LineageSegment,
        newSessionID: String,
        lineageThreadIDs: Set<String>,
        nextOrdinal: inout UInt64,
        writeBuffer: inout Data,
        into outHandle: FileHandle
    ) throws {
        guard segment.isPaginated, let startOrdinal = segment.headerOrdinal else {
            throw CodexCrossAccountForkError.rpcFailed(
                code: nil,
                message: "Paginated Codex rollout header is missing its ordinal."
            )
        }
        if let limit = segment.ordinalExclusiveLimit, limit <= startOrdinal {
            return
        }
        guard startOrdinal < UInt64.max else {
            throw CodexCrossAccountForkError.rpcFailed(
                code: nil,
                message: "Paginated Codex rollout header ordinal overflowed."
            )
        }
        var expectedOrdinal = startOrdinal + 1
        if let limit = segment.ordinalExclusiveLimit, expectedOrdinal >= limit {
            return
        }

        guard let inHandle = FileHandle(forReadingAtPath: segment.filePath) else {
            throw CodexCrossAccountForkError.rpcFailed(
                code: nil,
                message: "Could not read source Codex rollout file at '\(segment.filePath)'."
            )
        }
        defer { try? inHandle.close() }

        let role = segment.ordinalExclusiveLimit == nil ? "source" : "ancestor"
        var buffer = Data()
        let chunkSize = 256 * 1_024
        buffer.reserveCapacity(chunkSize * 2)
        var sawFirstNonEmptyLine = false
        var reachedLimit = false

        func flushWriteBufferIfNeeded() throws {
            if writeBuffer.count >= writeBufferFlushThreshold {
                try outHandle.write(contentsOf: writeBuffer)
                writeBuffer.removeAll(keepingCapacity: true)
            }
        }

        func processLine(_ rawLine: Data, isTrailingPartial: Bool) throws {
            let trimmed = trimASCIIWhitespace(rawLine)
            guard !trimmed.isEmpty else { return }
            if !sawFirstNonEmptyLine {
                sawFirstNonEmptyLine = true
                return // Skip segment's own line-0 session_meta.
            }
            if reachedLimit {
                return
            }
            try autoreleasepool {
                guard var obj = (try? JSONSerialization.jsonObject(with: trimmed)) as? [String: Any] else {
                    if isTrailingPartial {
                        if let limit = segment.ordinalExclusiveLimit, expectedOrdinal < limit {
                            throw CodexCrossAccountForkError.rpcFailed(
                                code: nil,
                                message: "Paginated Codex ancestor rollout ended with a truncated record at ordinal \(expectedOrdinal) before fork boundary \(limit)."
                            )
                        }
                        return
                    }
                    throw CodexCrossAccountForkError.rpcFailed(
                        code: nil,
                        message: "Source Codex rollout contains a corrupted JSON record and could not be cloned."
                    )
                }
                guard let ord = nonNegativeUInt64(obj["ordinal"]) else {
                    throw CodexCrossAccountForkError.rpcFailed(
                        code: nil,
                        message: "Paginated Codex \(role) rollout record is missing its ordinal."
                    )
                }
                if let limit = segment.ordinalExclusiveLimit, ord >= limit {
                    if expectedOrdinal < limit {
                        throw CodexCrossAccountForkError.rpcFailed(
                            code: nil,
                            message: "Paginated Codex ancestor rollout is missing expected ordinal \(expectedOrdinal) before fork boundary \(limit) (got \(ord))."
                        )
                    }
                    reachedLimit = true
                    return
                }
                guard ord == expectedOrdinal else {
                    throw CodexCrossAccountForkError.rpcFailed(
                        code: nil,
                        message: "Paginated Codex \(role) rollout is missing or out-of-order at ordinal \(expectedOrdinal) (got \(ord))."
                    )
                }
                guard expectedOrdinal < UInt64.max else {
                    throw CodexCrossAccountForkError.rpcFailed(
                        code: nil,
                        message: "Paginated Codex \(role) rollout ordinal overflowed at \(expectedOrdinal)."
                    )
                }
                expectedOrdinal += 1
                if let limit = segment.ordinalExclusiveLimit, expectedOrdinal >= limit {
                    reachedLimit = true
                }
                let recordType = obj["type"] as? String
                if recordType == "session_meta" {
                    return // Keep only the cloned target line-0 session_meta.
                }
                if rawLineMayContainExternalImageRef(trimmed), containsExternalImageBlobField(in: obj) {
                    throw CodexCrossAccountForkError.rpcFailed(
                        code: nil,
                        message: "This paginated Codex session references external image blobs (@codex-rollout-image:) that cannot be cloned across accounts directly. Use Context Fork (--context) instead."
                    )
                }
                var didMutatePayload = false
                if recordType == "event_msg", var payload = obj["payload"] as? [String: Any] {
                    if (payload["type"] as? String) == "thread_settings_applied" {
                        return // Stale source account settings; thread/resume writes fresh target settings.
                    }
                    if let rawThreadID = payload["thread_id"] as? String,
                       lineageThreadIDs.contains(rawThreadID.lowercased()) {
                        payload["thread_id"] = newSessionID
                        obj["payload"] = payload
                        didMutatePayload = true
                    }
                }
                let assignedOrdinal = nextOrdinal
                nextOrdinal += 1
                if !didMutatePayload {
                    if ord == assignedOrdinal {
                        writeBuffer.append(trimmed)
                        writeBuffer.append(0x0A)
                        try flushWriteBufferIfNeeded()
                        return
                    }
                    if appendRewrittenTopLevelOrdinal(
                        in: trimmed,
                        from: ord,
                        to: assignedOrdinal,
                        into: &writeBuffer
                    ) {
                        try flushWriteBufferIfNeeded()
                        return
                    }
                }
                obj["ordinal"] = assignedOrdinal
                let outBytes = try JSONSerialization.data(
                    withJSONObject: obj,
                    options: [.withoutEscapingSlashes]
                )
                writeBuffer.append(outBytes)
                writeBuffer.append(0x0A)
                try flushWriteBufferIfNeeded()
            }
        }

        while !reachedLimit {
            let chunk = try inHandle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty {
                if !buffer.isEmpty {
                    try processLine(buffer, isTrailingPartial: true)
                }
                break
            }
            let previousEnd = buffer.endIndex
            buffer.append(chunk)
            var cursor = buffer.startIndex
            var searchStart = max(cursor, previousEnd)
            while !reachedLimit, searchStart < buffer.endIndex,
                  let nl = buffer[searchStart...].firstIndex(of: 0x0A) {
                let line = Data(buffer[cursor..<nl])
                cursor = buffer.index(after: nl)
                searchStart = cursor
                try processLine(line, isTrailingPartial: false)
            }
            if cursor > buffer.startIndex {
                if cursor == buffer.endIndex {
                    buffer.removeAll(keepingCapacity: true)
                } else {
                    buffer.removeSubrange(buffer.startIndex..<cursor)
                }
            }
        }

        if let limit = segment.ordinalExclusiveLimit, expectedOrdinal < limit {
            throw CodexCrossAccountForkError.rpcFailed(
                code: nil,
                message: "Paginated Codex ancestor rollout ended at ordinal \(expectedOrdinal) before required fork boundary \(limit)."
            )
        }
    }

    private static let imageBearingKeys: Set<String> = [
        "image_url",
        "images",
        "input_images",
        "local_images",
        "image",
        "image_data_url",
    ]

    private static let imageItemTypes: Set<String> = [
        "image",
        "input_image",
        "output_image",
        "image_url",
        "localimage",
        "local_image",
        "imagegeneration",
        "image_generation",
        "image_generation_end",
        "image_generation_call",
    ]

    private static let imageFieldNestedKeys: Set<String> = [
        "image_url",
        "url",
        "data_url",
        "path",
        "image",
        "uri",
        "src",
    ]

    static func containsExternalImageBlobField(in obj: [String: Any]) -> Bool {
        containsExternalImageRef(in: obj, insideImageField: false)
    }

    private static func containsExternalImageRef(in value: Any, insideImageField: Bool) -> Bool {
        if insideImageField {
            if let str = value as? String {
                return isRolloutImageBlobRef(str)
            }
            if let array = value as? [Any] {
                return array.contains { containsExternalImageRef(in: $0, insideImageField: true) }
            }
            if let dict = value as? [String: Any] {
                return dict.contains { key, child in
                    imageFieldNestedKeys.contains(key.lowercased())
                        && containsExternalImageRef(in: child, insideImageField: true)
                }
            }
            return false
        }
        if let array = value as? [Any] {
            return array.contains { containsExternalImageRef(in: $0, insideImageField: false) }
        }
        if let dict = value as? [String: Any] {
            let itemType = (dict["type"] as? String)?.lowercased()
            let isImageItem = itemType.map { imageItemTypes.contains($0) } ?? false
            for (key, child) in dict {
                let lowerKey = key.lowercased()
                if imageBearingKeys.contains(lowerKey) {
                    if containsExternalImageRef(in: child, insideImageField: true) {
                        return true
                    }
                    continue
                }
                if isImageItem, lowerKey == "url" || lowerKey == "result" || lowerKey == "path" {
                    if containsExternalImageRef(in: child, insideImageField: true) {
                        return true
                    }
                    continue
                }
                if child is [String: Any] || child is [Any] {
                    if containsExternalImageRef(in: child, insideImageField: false) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func isRolloutImageBlobRef(_ str: String) -> Bool {
        guard str.hasPrefix("@codex-rollout-image:") else { return false }
        let digest = str.dropFirst("@codex-rollout-image:".count)
        return !digest.isEmpty && digest.allSatisfy(\.isHexDigit)
    }

    static func formatUTCISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func generateUUIDv7(excluding excluded: String) -> String {
        var rng = SystemRandomNumberGenerator()
        let lowerExcluded = excluded.lowercased()
        for _ in 0..<8 {
            let ms = UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
            var bytes = [UInt8](repeating: 0, count: 16)
            bytes[0] = UInt8((ms >> 40) & 0xFF)
            bytes[1] = UInt8((ms >> 32) & 0xFF)
            bytes[2] = UInt8((ms >> 24) & 0xFF)
            bytes[3] = UInt8((ms >> 16) & 0xFF)
            bytes[4] = UInt8((ms >> 8) & 0xFF)
            bytes[5] = UInt8(ms & 0xFF)
            let r1 = rng.next()
            let r2 = rng.next()
            bytes[6] = UInt8((r1 >> 8) & 0x0F) | 0x70
            bytes[7] = UInt8(r1 & 0xFF)
            bytes[8] = UInt8((r2 >> 56) & 0x3F) | 0x80
            bytes[9] = UInt8((r2 >> 48) & 0xFF)
            bytes[10] = UInt8((r2 >> 40) & 0xFF)
            bytes[11] = UInt8((r2 >> 32) & 0xFF)
            bytes[12] = UInt8((r2 >> 24) & 0xFF)
            bytes[13] = UInt8((r2 >> 16) & 0xFF)
            bytes[14] = UInt8((r2 >> 8) & 0xFF)
            bytes[15] = UInt8(r2 & 0xFF)
            let hex = bytes.map { String(format: "%02x", $0) }.joined()
            let candidate = "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
            if candidate != lowerExcluded {
                return candidate
            }
        }
        return UUID().uuidString.lowercased()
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

    static func trimASCIIWhitespace(_ data: Data) -> Data {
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

/// Fast stream-cloner for large **non-paginated** Codex cross-account rollouts
/// (`>= minimumBytes`, default 512 KiB). Rewrites line-0 `session_meta`, scans
/// body lines with a sound 5-marker byte prefilter (passing clean lines through
/// at raw memory bandwidth), and registers via `thread/resume(excludeTurns: true)`
/// instead of serializing hundreds of MB of turns through `thread/fork`.
enum CodexNonPaginatedRolloutCloner {
    static let defaultMinimumBytes: UInt64 = 512 * 1_024
    private static let writeBufferFlushThreshold = 512 * 1_024
    private static let sessionMetaMarkerBytes = Data("session_meta".utf8)
    private static let threadSettingsMarkerBytes = Data("thread_settings_applied".utf8)
    private static let threadIDMarkerBytes = Data("thread_id".utf8)

    private static func sliceRequiresInspection(_ slice: Data.SubSequence) -> Bool {
        let count = slice.count
        guard count > 0 else { return false }
        return slice.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            let hasAt = memchr(base, 0x40, count) != nil
            let hasBackslash = memchr(base, 0x5C, count) != nil
            if hasAt {
                let foundMarker = rolloutImageMarkerBytes.withUnsafeBytes { nRaw in
                    memmem(base, count, nRaw.baseAddress, rolloutImageMarkerBytes.count) != nil
                }
                if foundMarker { return true }
            }
            if hasBackslash {
                let foundUnicode = unicodeEscapeMarkerBytes.withUnsafeBytes { nRaw in
                    memmem(base, count, nRaw.baseAddress, unicodeEscapeMarkerBytes.count) != nil
                }
                if foundUnicode { return true }
            }
            for needle in [sessionMetaMarkerBytes, threadSettingsMarkerBytes, threadIDMarkerBytes] {
                let found = needle.withUnsafeBytes { nRaw in
                    memmem(base, count, nRaw.baseAddress, needle.count) != nil
                }
                if found { return true }
            }
            return false
        }
    }

    private static let rolloutImageMarkerBytes = Data("codex-rollout-image:".utf8)
    private static let unicodeEscapeMarkerBytes = Data(#"\u"#.utf8)

    private enum LineValidationResult {
        case valid
        case invalid
        case needsFoundation
    }

    /// Zero-allocation, register-resident strict RFC 3629 UTF-8 + RFC 8259 JSON
    /// object validator for fast-cloned non-paginated lines (R05). Uses `SIMD16<UInt8>`
    /// for plain printable ASCII inside strings and delegates `\u` surrogate escapes
    /// or nesting depth > 256 to `JSONSerialization`.
    private struct JSONLineValidator {
        let raw: UnsafeRawPointer
        let bytes: UnsafePointer<UInt8>
        let count: Int
        var idx: Int = 0
        var needsFoundation: Bool = false

        @inline(__always)
        init(bytes: UnsafePointer<UInt8>, count: Int) {
            self.raw = UnsafeRawPointer(bytes)
            self.bytes = bytes
            self.count = count
        }

        @inline(__always)
        mutating func skipWS() {
            while idx < count {
                let b = bytes[idx]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    idx &+= 1
                } else {
                    break
                }
            }
        }

        @inline(__always)
        static func isHexDigit(_ b: UInt8) -> Bool {
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }

        @inline(__always)
        static func hexValue(_ b: UInt8) -> UInt16 {
            if b >= 0x30 && b <= 0x39 { return UInt16(b &- 0x30) }
            if b >= 0x41 && b <= 0x46 { return UInt16(b &- 0x41 &+ 10) }
            return UInt16(b &- 0x61 &+ 10)
        }

        @inline(__always)
        mutating func parseString() -> Bool {
            guard idx < count, bytes[idx] == 0x22 else { return false }
            idx &+= 1
            let minPlain = SIMD16<UInt8>(repeating: 0x20)
            let maxPlain = SIMD16<UInt8>(repeating: 0x7F)
            let quote = SIMD16<UInt8>(repeating: 0x22)
            let backslash = SIMD16<UInt8>(repeating: 0x5C)
            let allTrue = SIMDMask<SIMD16<UInt8>.MaskStorage>(repeating: true)
            let limit16 = count &- 16
            while idx < count {
                while idx <= limit16 {
                    let v = raw.loadUnaligned(fromByteOffset: idx, as: SIMD16<UInt8>.self)
                    let plain = (v .>= minPlain) .& (v .<= maxPlain) .& (v .!= quote) .& (v .!= backslash)
                    if plain == allTrue {
                        idx &+= 16
                        continue
                    }
                    break
                }
                guard idx < count else { return false }
                let b = bytes[idx]
                if b == 0x22 {
                    idx &+= 1
                    return true
                }
                if b < 0x20 { return false }
                if b < 0x80 {
                    if b == 0x5C {
                        idx &+= 1
                        guard idx < count else { return false }
                        let esc = bytes[idx]
                        switch esc {
                        case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                            idx &+= 1
                        case 0x75:
                            guard idx &+ 4 < count else { return false }
                            let h0 = bytes[idx &+ 1]
                            let h1 = bytes[idx &+ 2]
                            let h2 = bytes[idx &+ 3]
                            let h3 = bytes[idx &+ 4]
                            guard Self.isHexDigit(h0), Self.isHexDigit(h1), Self.isHexDigit(h2), Self.isHexDigit(h3) else {
                                return false
                            }
                            let codeUnit = (Self.hexValue(h0) << 12) | (Self.hexValue(h1) << 8) | (Self.hexValue(h2) << 4) | Self.hexValue(h3)
                            idx &+= 5
                            if codeUnit >= 0xD800 && codeUnit <= 0xDFFF {
                                needsFoundation = true
                            }
                        default:
                            return false
                        }
                    } else {
                        idx &+= 1
                    }
                    continue
                }
                // Strict RFC 3629 multi-byte UTF-8 validation inline inside strings.
                if b >= 0xC2, b <= 0xDF {
                    guard idx &+ 1 < count, (bytes[idx &+ 1] & 0xC0) == 0x80 else { return false }
                    idx &+= 2
                } else if b >= 0xE0, b <= 0xEF {
                    guard idx &+ 2 < count else { return false }
                    let b1 = bytes[idx &+ 1]
                    let b2 = bytes[idx &+ 2]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
                    if b == 0xE0, b1 < 0xA0 { return false }
                    if b == 0xED, b1 >= 0xA0 { return false }
                    idx &+= 3
                } else if b >= 0xF0, b <= 0xF4 {
                    guard idx &+ 3 < count else { return false }
                    let b1 = bytes[idx &+ 1]
                    let b2 = bytes[idx &+ 2]
                    let b3 = bytes[idx &+ 3]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
                    if b == 0xF0, b1 < 0x90 { return false }
                    if b == 0xF4, b1 > 0x8F { return false }
                    idx &+= 4
                } else {
                    return false
                }
            }
            return false
        }

        mutating func parseNumber() -> Bool {
            if idx < count, bytes[idx] == 0x2D { idx &+= 1 }
            guard idx < count else { return false }
            let first = bytes[idx]
            if first == 0x30 {
                idx &+= 1
            } else if first >= 0x31 && first <= 0x39 {
                idx &+= 1
                while idx < count, bytes[idx] >= 0x30 && bytes[idx] <= 0x39 { idx &+= 1 }
            } else {
                return false
            }
            if idx < count, bytes[idx] == 0x2E {
                idx &+= 1
                guard idx < count, bytes[idx] >= 0x30 && bytes[idx] <= 0x39 else { return false }
                while idx < count, bytes[idx] >= 0x30 && bytes[idx] <= 0x39 { idx &+= 1 }
            }
            if idx < count, bytes[idx] == 0x65 || bytes[idx] == 0x45 {
                idx &+= 1
                if idx < count, bytes[idx] == 0x2B || bytes[idx] == 0x2D { idx &+= 1 }
                guard idx < count, bytes[idx] >= 0x30 && bytes[idx] <= 0x39 else { return false }
                while idx < count, bytes[idx] >= 0x30 && bytes[idx] <= 0x39 { idx &+= 1 }
            }
            return true
        }

        mutating func parseValue(depth: Int) -> Bool {
            if depth > 256 {
                needsFoundation = true
                return false
            }
            skipWS()
            guard idx < count else { return false }
            switch bytes[idx] {
            case 0x7B: // '{'
                idx &+= 1
                skipWS()
                if idx < count, bytes[idx] == 0x7D {
                    idx &+= 1
                    return true
                }
                while true {
                    skipWS()
                    guard parseString() else { return false }
                    skipWS()
                    guard idx < count, bytes[idx] == 0x3A else { return false }
                    idx &+= 1
                    guard parseValue(depth: depth &+ 1) else { return false }
                    skipWS()
                    guard idx < count else { return false }
                    if bytes[idx] == 0x2C { idx &+= 1; continue }
                    if bytes[idx] == 0x7D { idx &+= 1; return true }
                    return false
                }
            case 0x5B: // '['
                idx &+= 1
                skipWS()
                if idx < count, bytes[idx] == 0x5D {
                    idx &+= 1
                    return true
                }
                while true {
                    guard parseValue(depth: depth &+ 1) else { return false }
                    skipWS()
                    guard idx < count else { return false }
                    if bytes[idx] == 0x2C { idx &+= 1; continue }
                    if bytes[idx] == 0x5D { idx &+= 1; return true }
                    return false
                }
            case 0x22:
                return parseString()
            case 0x74: // true
                guard idx &+ 4 <= count,
                      bytes[idx &+ 1] == 0x72, bytes[idx &+ 2] == 0x75, bytes[idx &+ 3] == 0x65 else { return false }
                idx &+= 4
                return true
            case 0x66: // false
                guard idx &+ 5 <= count,
                      bytes[idx &+ 1] == 0x61, bytes[idx &+ 2] == 0x6C, bytes[idx &+ 3] == 0x73, bytes[idx &+ 4] == 0x65 else { return false }
                idx &+= 5
                return true
            case 0x6E: // null
                guard idx &+ 4 <= count,
                      bytes[idx &+ 1] == 0x75, bytes[idx &+ 2] == 0x6C, bytes[idx &+ 3] == 0x6C else { return false }
                idx &+= 4
                return true
            case 0x2D, 0x30...0x39:
                return parseNumber()
            default:
                return false
            }
        }

        mutating func validateTopLevelObject() -> LineValidationResult {
            skipWS()
            // Codex rollout records are top-level JSON objects.
            guard idx < count, bytes[idx] == 0x7B else { return .invalid }
            let ok = parseValue(depth: 0)
            if needsFoundation { return .needsFoundation }
            guard ok else { return .invalid }
            skipWS()
            return idx == count ? .valid : .invalid
        }
    }

    private static func isValidCompleteJSONObjectLine(_ slice: Data.SubSequence) -> Bool {
        slice.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return true }
            return isValidTrimmedJSONObjectBytes(base, count: raw.count)
        }
    }

    private static func isValidTrimmedJSONObjectBytes(_ base: UnsafePointer<UInt8>, count: Int) -> Bool {
        var s = 0
        var e = count
        while s < e, base[s] == 0x20 || base[s] == 0x09 || base[s] == 0x0D { s &+= 1 }
        while e > s, base[e &- 1] == 0x20 || base[e &- 1] == 0x09 || base[e &- 1] == 0x0D { e &-= 1 }
        guard s < e else { return true } // Blank line
        var validator = JSONLineValidator(bytes: base + s, count: e &- s)
        switch validator.validateTopLevelObject() {
        case .valid:
            return true
        case .invalid:
            return false
        case .needsFoundation:
            return autoreleasepool {
                (try? JSONSerialization.jsonObject(with: Data(bytes: base + s, count: e &- s))) is [String: Any]
            }
        }
    }

    private static func validateCompleteChunkLines(_ completeSlice: Data.SubSequence) -> Bool {
        completeSlice.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return true }
            let total = raw.count
            var offset = 0
            while offset < total {
                let nlPtr = memchr(base + offset, 0x0A, total &- offset)
                let lineEnd = nlPtr.map { UnsafePointer($0.assumingMemoryBound(to: UInt8.self)) - base } ?? total
                if !isValidTrimmedJSONObjectBytes(base + offset, count: lineEnd &- offset) {
                    return false
                }
                offset = lineEnd < total ? lineEnd &+ 1 : total
            }
            return true
        }
    }

    static func isEligibleForFastClone(
        rolloutPath: String,
        sourceSessionID: String,
        meta: CodexPaginatedRolloutMaterializer.ParsedSessionMeta,
        minimumBytes: UInt64 = defaultMinimumBytes
    ) -> Bool {
        guard !meta.isPaginated, meta.forkedFromOrdinalExclusive == nil else {
            return false
        }
        #if os(macOS)
            var fileStat = stat()
            guard stat(rolloutPath, &fileStat) == 0,
                  (fileStat.st_mode & S_IFMT) == S_IFREG,
                  UInt64(max(0, fileStat.st_size)) >= minimumBytes else {
                return false
            }
        #else
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: rolloutPath),
                  let size = attrs[.size] as? NSNumber,
                  size.uint64Value >= minimumBytes else {
                return false
            }
        #endif
        do {
            try CodexPaginatedRolloutMaterializer.verifySessionOwnership(
                meta: meta,
                expectedSessionID: sourceSessionID,
                role: "source"
            )
            return true
        } catch {
            return false
        }
    }

    /// Returns `nil` when the rollout is below `minimumBytes`, paginated, has
    /// unrecognized/mismatched metadata, contains external image refs, or has
    /// malformed JSON (letting `CodexForkClient` fall back cleanly to `thread/fork`).
    /// Throws `CodexCrossAccountForkError` if target directory boundary checks fail.
    static func cloneIfEligible(
        request: CodexForkRequest,
        minimumBytes: UInt64 = defaultMinimumBytes,
        now: Date = Date()
    ) throws -> CodexPaginatedRolloutMaterializer.ClonedPaginatedRollout? {
        guard let staged = try stageIfEligible(request: request, minimumBytes: minimumBytes, now: now) else {
            return nil
        }
        var committed = false
        defer {
            if !committed {
                staged.discard()
            }
        }
        let cloned = try staged.commit()
        committed = true
        return cloned
    }

    /// Stages a large non-paginated rollout into a hidden `.ctrlx-fork-*.tmp` file
    /// without exposing any formal `rollout-*.jsonl` until the caller commits after
    /// persisting any write-ahead anti-duplicate Fork guard (R7).
    static func stageIfEligible(
        request: CodexForkRequest,
        minimumBytes: UInt64 = defaultMinimumBytes,
        now: Date = Date()
    ) throws -> CodexPaginatedRolloutMaterializer.StagedClonedRollout? {
        #if os(macOS)
            var fileStat = stat()
            guard stat(request.sourceRolloutPath, &fileStat) == 0,
                  (fileStat.st_mode & S_IFMT) == S_IFREG,
                  UInt64(max(0, fileStat.st_size)) >= minimumBytes else {
                return nil
            }
        #else
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: request.sourceRolloutPath),
                  let size = attrs[.size] as? NSNumber,
                  size.uint64Value >= minimumBytes else {
                return nil
            }
        #endif

        guard let leafMeta = try CodexPaginatedRolloutMaterializer.readFirstSessionMeta(atPath: request.sourceRolloutPath),
              !leafMeta.isPaginated,
              leafMeta.forkedFromOrdinalExclusive == nil else {
            return nil
        }

        do {
            try CodexPaginatedRolloutMaterializer.verifySessionOwnership(
                meta: leafMeta,
                expectedSessionID: request.sourceSessionID,
                role: "source"
            )
        } catch {
            return nil
        }

        let inferredSource = request.sourceConfigRoot
            ?? CodexPaginatedRolloutMaterializer.inferCodexRoot(fromRolloutPath: request.sourceRolloutPath)
        let targetPlan = try CodexPaginatedRolloutMaterializer.validateTargetDayDirectoryBoundary(
            targetConfigRoot: request.targetConfigRoot,
            sourceConfigRoot: inferredSource,
            now: now
        )

        let fm = FileManager.default
        try fm.createDirectory(
            at: targetPlan.dayDirectoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let resolvedDayPath = targetPlan.dayDirectoryURL.resolvingSymlinksInPath().standardizedFileURL.path
        try CodexPaginatedRolloutMaterializer.assertPathInsideTargetRoot(
            resolvedDayPath,
            resolvedTargetRoot: targetPlan.resolvedTargetRoot,
            resolvedSourceRoot: targetPlan.resolvedSourceRoot
        )

        let newSessionID = CodexPaginatedRolloutMaterializer.generateUUIDv7(excluding: request.sourceSessionID)
        let fileName = "rollout-\(targetPlan.year)-\(targetPlan.month)-\(targetPlan.day)T\(targetPlan.hour)-\(targetPlan.minute)-\(targetPlan.second)-\(newSessionID).jsonl"
        let finalURL = URL(fileURLWithPath: resolvedDayPath, isDirectory: true).appendingPathComponent(fileName)
        let tempURL = URL(fileURLWithPath: resolvedDayPath, isDirectory: true)
            .appendingPathComponent(".ctrlx-fork-\(UUID().uuidString.lowercased()).tmp")

        let nowUTC = CodexPaginatedRolloutMaterializer.formatUTCISO8601(now)
        var staged = false
        defer {
            if !staged {
                try? fm.removeItem(at: tempURL)
            }
        }

        guard fm.createFile(atPath: tempURL.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let inHandle = FileHandle(forReadingAtPath: request.sourceRolloutPath) else {
            return nil
        }
        defer { try? inHandle.close() }

        let outHandle = try FileHandle(forWritingTo: tempURL)
        var shouldFallbackToThreadFork = false
        do {
            // Line 0: rewritten non-paginated session_meta for target account.
            var headerEnvelope = leafMeta.envelope
            headerEnvelope["timestamp"] = nowUTC
            headerEnvelope["type"] = "session_meta"
            var headerPayload = leafMeta.payload
            headerPayload["id"] = newSessionID
            if headerPayload["session_id"] != nil {
                headerPayload["session_id"] = newSessionID
            }
            headerPayload["forked_from_id"] = request.sourceSessionID
            headerPayload["timestamp"] = nowUTC
            headerPayload["cwd"] = request.projectPath
            headerPayload["model_provider"] = "openai"
            headerPayload["account_scoped"] = true
            for key in CodexPaginatedRolloutMaterializer.strippedSessionMetaPayloadKeys {
                headerPayload.removeValue(forKey: key)
            }
            headerEnvelope["payload"] = headerPayload
            var headerBytes = try JSONSerialization.data(
                withJSONObject: headerEnvelope,
                options: [.withoutEscapingSlashes]
            )
            headerBytes.append(0x0A)
            try outHandle.write(contentsOf: headerBytes)

            let expectedLowerID = request.sourceSessionID.lowercased()
            let chunkSize = 1_024 * 1_024
            var readBuffer = Data()
            readBuffer.reserveCapacity(chunkSize * 2)
            var writeBuffer = Data()
            writeBuffer.reserveCapacity(writeBufferFlushThreshold + 64 * 1_024)
            var sawFirstNonEmptyLine = false

            func flushWriteBufferIfNeeded(force: Bool = false) throws {
                if force ? !writeBuffer.isEmpty : writeBuffer.count >= writeBufferFlushThreshold {
                    try outHandle.write(contentsOf: writeBuffer)
                    writeBuffer.removeAll(keepingCapacity: !force)
                }
            }

            func processLine(_ rawLine: Data, isTrailingPartial: Bool) throws {
                let trimmed = CodexPaginatedRolloutMaterializer.trimASCIIWhitespace(rawLine)
                guard !trimmed.isEmpty else { return }
                if !sawFirstNonEmptyLine {
                    sawFirstNonEmptyLine = true
                    return // Skip source line-0 session_meta.
                }
                if !isTrailingPartial && !sliceRequiresInspection(trimmed[...]) {
                    guard isValidCompleteJSONObjectLine(trimmed[...]) else {
                        shouldFallbackToThreadFork = true
                        return
                    }
                    writeBuffer.append(trimmed)
                    writeBuffer.append(0x0A)
                    try flushWriteBufferIfNeeded()
                    return
                }
                try autoreleasepool {
                    guard var obj = (try? JSONSerialization.jsonObject(with: trimmed)) as? [String: Any] else {
                        if isTrailingPartial {
                            return // Drop incomplete trailing mid-append line.
                        }
                        shouldFallbackToThreadFork = true
                        return
                    }
                    let recordType = obj["type"] as? String
                    if recordType == "session_meta" {
                        return
                    }
                    if CodexPaginatedRolloutMaterializer.rawLineMayContainExternalImageRef(trimmed),
                       CodexPaginatedRolloutMaterializer.containsExternalImageBlobField(in: obj) {
                        shouldFallbackToThreadFork = true
                        return
                    }
                    if recordType == "event_msg", var payload = obj["payload"] as? [String: Any] {
                        if (payload["type"] as? String) == "thread_settings_applied" {
                            return
                        }
                        if let rawThreadID = payload["thread_id"] as? String,
                           rawThreadID.lowercased() == expectedLowerID {
                            payload["thread_id"] = newSessionID
                            obj["payload"] = payload
                            let outBytes = try JSONSerialization.data(
                                withJSONObject: obj,
                                options: [.withoutEscapingSlashes]
                            )
                            writeBuffer.append(outBytes)
                            writeBuffer.append(0x0A)
                            try flushWriteBufferIfNeeded()
                            return
                        }
                    }
                    writeBuffer.append(trimmed)
                    writeBuffer.append(0x0A)
                    try flushWriteBufferIfNeeded()
                }
            }

            while !shouldFallbackToThreadFork {
                let chunk = try inHandle.read(upToCount: chunkSize) ?? Data()
                if chunk.isEmpty {
                    if !readBuffer.isEmpty {
                        try processLine(readBuffer, isTrailingPartial: true)
                    }
                    break
                }
                let previousEnd = readBuffer.endIndex
                readBuffer.append(chunk)
                var cursor = readBuffer.startIndex
                var searchStart = max(cursor, previousEnd)

                // Consume line-0 (and any leading blank lines) first before whole-chunk passthrough.
                while !sawFirstNonEmptyLine, searchStart < readBuffer.endIndex,
                      let nl = readBuffer[searchStart...].firstIndex(of: 0x0A) {
                    let line = Data(readBuffer[cursor..<nl])
                    cursor = readBuffer.index(after: nl)
                    searchStart = cursor
                    try processLine(line, isTrailingPartial: false)
                }

                // Whole-chunk zero-copy passthrough: once past line-0, search ONLY the newly
                // appended range `[max(cursor, previousEnd)...]` for the last newline (O(N)
                // total even on multi-MB single JSONL lines, R12), then check complete lines
                // in one contiguous C `memmem` pass + strict RFC 3629/8259 validation (R05).
                let nlSearchStart = max(cursor, searchStart)
                if sawFirstNonEmptyLine, nlSearchStart < readBuffer.endIndex,
                   let lastNL = readBuffer[nlSearchStart...].lastIndex(of: 0x0A) {
                    let afterLastNL = readBuffer.index(after: lastNL)
                    let completeSlice = readBuffer[cursor..<afterLastNL]
                    if !sliceRequiresInspection(completeSlice) {
                        if validateCompleteChunkLines(completeSlice) {
                            try flushWriteBufferIfNeeded(force: true)
                            try outHandle.write(contentsOf: completeSlice)
                            cursor = afterLastNL
                        } else {
                            shouldFallbackToThreadFork = true
                        }
                    } else {
                        while !shouldFallbackToThreadFork, cursor < afterLastNL,
                              let nl = readBuffer[cursor..<afterLastNL].firstIndex(of: 0x0A) {
                            let line = Data(readBuffer[cursor..<nl])
                            cursor = readBuffer.index(after: nl)
                            try processLine(line, isTrailingPartial: false)
                        }
                    }
                }

                if cursor > readBuffer.startIndex {
                    if cursor == readBuffer.endIndex {
                        readBuffer.removeAll(keepingCapacity: true)
                    } else {
                        readBuffer.removeSubrange(readBuffer.startIndex..<cursor)
                    }
                }
            }

            if !shouldFallbackToThreadFork {
                try flushWriteBufferIfNeeded(force: true)
                try outHandle.synchronize()
            }
            try outHandle.close()
        } catch {
            try? outHandle.close()
            throw error
        }

        if shouldFallbackToThreadFork {
            return nil
        }

        staged = true
        return CodexPaginatedRolloutMaterializer.StagedClonedRollout(
            sessionID: newSessionID,
            tempPath: tempURL.path,
            finalPath: finalURL.path
        )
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

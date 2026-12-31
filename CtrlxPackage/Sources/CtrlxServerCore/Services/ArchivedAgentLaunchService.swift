import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

package struct ArchivedAgentLaunchError: Error, LocalizedError, Equatable, Sendable {
    package let message: String

    package init(_ message: String) {
        self.message = message
    }

    package var errorDescription: String? {
        message
    }
}

package struct ActiveArchivedAgentMatch: Equatable, Sendable {
    package let roomID: UUID
    package let roomName: String
    package let windowID: String
    package let paneID: String

    package init(roomID: UUID, roomName: String, windowID: String, paneID: String) {
        self.roomID = roomID
        self.roomName = roomName
        self.windowID = windowID
        self.paneID = paneID
    }
}

/// Host-authoritative Resume & Fork launcher for archived Agent tabs.
/// Guarantees Host-level concurrent Resume deduplication, cross-Room active conversation
/// detection, Fork request-ID idempotency (preventing duplicate side effects for engines
/// like Antigravity), and hidden-Room restoration without merging distinct UUID Rooms.
@MainActor
final package class ArchivedAgentLaunchService {
    private struct ResumeSessionKey: Hashable {
        package let pluginID: String
        package let sessionID: String
    }

    private struct CachedOperation {
        package let roomID: UUID
        package let recordID: UUID
        package let task: Task<ArchivedAgentLaunchResult, Error>
    }

    private struct PendingResumedPane {
        package let result: ArchivedAgentLaunchResult
        package let launchedAt: ContinuousClock.Instant
    }

    private static let maxCachedOperations = 128

    private let store: ArchivedAgentStore
    private let resumingCore: @MainActor (String) -> (any AgentSessionResuming)?
    private let forkingCore: @MainActor (String) -> (any AgentSessionForking)?
    private let directoryExists: @MainActor (String) -> Bool
    private let now: @MainActor () -> ContinuousClock.Instant
    private let findActiveConversation: @MainActor (_ pluginID: String, _ sessionID: String) async -> ActiveArchivedAgentMatch?
    private let findPendingResumedPane: @MainActor (
        _ launched: ArchivedAgentLaunchResult,
        _ elapsed: Duration,
        _ pluginID: String,
        _ sessionID: String
    ) async -> ActiveArchivedAgentMatch?
    private let launchInRoom: @MainActor (
        _ record: ArchivedAgentRecord,
        _ windowTitle: String,
        _ launch: AgentForkLaunch,
        _ isFork: Bool
    ) async throws -> ArchivedAgentLaunchResult

    private var inFlightResumesBySession: [ResumeSessionKey: Task<ArchivedAgentLaunchResult, Error>] = [:]
    /// Retains a recently launched Resume pane while the Agent CLI boots and before it reports its sessionID,
    /// closing the duplicate-launch window across callers with different request IDs.
    private var pendingResumedPanes: [ResumeSessionKey: PendingResumedPane] = [:]
    private var resumeOperations: [UUID: CachedOperation] = [:]
    private var completedResumeIDs: [UUID] = []
    private var forkOperations: [UUID: CachedOperation] = [:]
    private var completedForkIDs: [UUID] = []

    package init(
        store: ArchivedAgentStore,
        resumingCore: @escaping @MainActor (String) -> (any AgentSessionResuming)?,
        forkingCore: @escaping @MainActor (String) -> (any AgentSessionForking)?,
        directoryExists: @escaping @MainActor (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        findActiveConversation: @escaping @MainActor (_ pluginID: String, _ sessionID: String) async -> ActiveArchivedAgentMatch?,
        findPendingResumedPane: @escaping @MainActor (
            _ launched: ArchivedAgentLaunchResult,
            _ elapsed: Duration,
            _ pluginID: String,
            _ sessionID: String
        ) async -> ActiveArchivedAgentMatch? = { _, _, _, _ in nil },
        launchInRoom: @escaping @MainActor (
            _ record: ArchivedAgentRecord,
            _ windowTitle: String,
            _ launch: AgentForkLaunch,
            _ isFork: Bool
        ) async throws -> ArchivedAgentLaunchResult
    ) {
        self.store = store
        self.resumingCore = resumingCore
        self.forkingCore = forkingCore
        self.directoryExists = directoryExists
        self.now = now
        self.findActiveConversation = findActiveConversation
        self.findPendingResumedPane = findPendingResumedPane
        self.launchInRoom = launchInRoom
    }

    /// Resumes an archived Agent tab.
    /// - Replays the exact result for a duplicate `requestID`.
    /// - Deduplicates concurrent Resume requests for the same `(pluginID, sessionID)` across callers.
    /// - Detects an already-running pane for `(pluginID, sessionID)` in any Room and focuses it instead of spawning a duplicate.
    package func resume(roomID: UUID, id: UUID, requestID: UUID) async throws -> ArchivedAgentLaunchResult {
        if let existing = resumeOperations[requestID] {
            guard existing.roomID == roomID, existing.recordID == id else {
                throw ArchivedAgentLaunchError("A Resume retry must target the same archived Agent tab.")
            }
            return try await existing.task.value
        }

        guard let record = store.record(roomID: roomID, id: id) else {
            throw ArchivedAgentLaunchError("This archived Agent tab no longer exists.")
        }

        let sessionKey = ResumeSessionKey(pluginID: record.summary.pluginID, sessionID: record.summary.sessionID)
        if let activeTask = inFlightResumesBySession[sessionKey] {
            let joiningTask = Task<ArchivedAgentLaunchResult, Error> {
                let firstResult = try await activeTask.value
                return ArchivedAgentLaunchResult(
                    roomID: firstResult.roomID,
                    roomName: firstResult.roomName,
                    windowID: firstResult.windowID,
                    paneID: firstResult.paneID,
                    alreadyRunning: true,
                    restoredHiddenRoom: false
                )
            }
            resumeOperations[requestID] = CachedOperation(roomID: roomID, recordID: id, task: joiningTask)
            let result = await joiningTask.result
            recordCompleted(&resumeOperations, order: &completedResumeIDs, requestID: requestID)
            return try result.get()
        }

        let task = Task<ArchivedAgentLaunchResult, Error> {
            try await self.performResume(record)
        }
        inFlightResumesBySession[sessionKey] = task
        resumeOperations[requestID] = CachedOperation(roomID: roomID, recordID: id, task: task)
        let result = await task.result
        inFlightResumesBySession.removeValue(forKey: sessionKey)
        recordCompleted(&resumeOperations, order: &completedResumeIDs, requestID: requestID)
        return try result.get()
    }

    /// Forks a new conversation from an archived Agent tab.
    /// - Strictly idempotent by `requestID` so retries after lost receipts never re-run
    ///   native side-effecting Fork commands (such as Antigravity ACP copy).
    /// - Leaves the original archived record untouched.
    package func fork(roomID: UUID, id: UUID, requestID: UUID) async throws -> ArchivedAgentLaunchResult {
        if let existing = forkOperations[requestID] {
            guard existing.roomID == roomID, existing.recordID == id else {
                throw ArchivedAgentLaunchError("A Fork retry must target the same archived Agent tab.")
            }
            return try await existing.task.value
        }

        guard let record = store.record(roomID: roomID, id: id) else {
            throw ArchivedAgentLaunchError("This archived Agent tab no longer exists.")
        }

        let task = Task<ArchivedAgentLaunchResult, Error> {
            try await self.performFork(record)
        }
        forkOperations[requestID] = CachedOperation(roomID: roomID, recordID: id, task: task)
        let result = await task.result
        recordCompleted(&forkOperations, order: &completedForkIDs, requestID: requestID)
        return try result.get()
    }

    // MARK: - Execution

    private func existingActiveOrPendingResult(for record: ArchivedAgentRecord) async -> ArchivedAgentLaunchResult? {
        let sessionKey = ResumeSessionKey(pluginID: record.summary.pluginID, sessionID: record.summary.sessionID)
        if let active = await findActiveConversation(record.summary.pluginID, record.summary.sessionID) {
            pendingResumedPanes.removeValue(forKey: sessionKey)
            return ArchivedAgentLaunchResult(
                roomID: active.roomID,
                roomName: active.roomName,
                windowID: active.windowID,
                paneID: active.paneID,
                alreadyRunning: true,
                restoredHiddenRoom: false
            )
        }
        if let pending = pendingResumedPanes[sessionKey] {
            let elapsed = now() - pending.launchedAt
            if let liveMatch = await findPendingResumedPane(pending.result, elapsed, record.summary.pluginID, record.summary.sessionID) {
                return ArchivedAgentLaunchResult(
                    roomID: liveMatch.roomID,
                    roomName: liveMatch.roomName,
                    windowID: liveMatch.windowID,
                    paneID: liveMatch.paneID,
                    alreadyRunning: true,
                    restoredHiddenRoom: false
                )
            }
            pendingResumedPanes.removeValue(forKey: sessionKey)
        }
        return nil
    }

    private func performResume(_ record: ArchivedAgentRecord) async throws -> ArchivedAgentLaunchResult {
        if let existing = await existingActiveOrPendingResult(for: record) {
            return existing
        }

        let projectPath = record.descriptor.projectPath
        guard directoryExists(projectPath) else {
            throw ArchivedAgentLaunchError("The original project directory no longer exists: \(projectPath)")
        }
        guard let core = resumingCore(record.descriptor.pluginID) else {
            throw ArchivedAgentLaunchError("This Agent plugin (\(record.descriptor.pluginID)) is unavailable or does not support Resume.")
        }

        let launch = try await core.commandForResume(record.descriptor)

        if let existing = await existingActiveOrPendingResult(for: record) {
            return existing
        }

        let windowTitle = record.summary.title.isEmpty ? record.summary.pluginID : record.summary.title
        let launched = try await launchInRoom(record, windowTitle, launch, false)
        let sessionKey = ResumeSessionKey(pluginID: record.summary.pluginID, sessionID: record.summary.sessionID)
        pendingResumedPanes[sessionKey] = PendingResumedPane(result: launched, launchedAt: now())
        return launched
    }

    private func performFork(_ record: ArchivedAgentRecord) async throws -> ArchivedAgentLaunchResult {
        let projectPath = record.descriptor.projectPath
        guard directoryExists(projectPath) else {
            throw ArchivedAgentLaunchError("The original project directory no longer exists: \(projectPath)")
        }
        guard let core = forkingCore(record.descriptor.pluginID) else {
            throw ArchivedAgentLaunchError("This Agent plugin (\(record.descriptor.pluginID)) is unavailable or does not support Fork.")
        }

        let invocation = Self.locatingInvocation(from: record.descriptor)
        let useInheriting = record.descriptor.automaticResumeUnavailableReason == nil && invocation != nil

        if core.forkHasSideEffects {
            try await core.validateFork(
                sessionID: record.descriptor.sessionID,
                projectPath: projectPath,
                locatingWith: invocation,
                inheriting: useInheriting,
                targetProviderID: record.descriptor.providerID
            )
        }

        let launch: AgentForkLaunch = if useInheriting, let invocation {
            try await core.commandForFork(
                sessionID: record.descriptor.sessionID,
                projectPath: projectPath,
                inheriting: invocation
            )
        } else if let providerForking = core as? any AgentProviderForking {
            try await providerForking.commandForFork(
                sessionID: record.descriptor.sessionID,
                projectPath: projectPath,
                targetProviderID: record.descriptor.providerID,
                locatingWith: invocation
            )
        } else if let sourceForking = core as? any AgentSourceSessionForking, let invocation {
            try await sourceForking.commandForFork(
                sessionID: record.descriptor.sessionID,
                projectPath: projectPath,
                locatingWith: invocation
            )
        } else {
            try await core.commandForFork(
                sessionID: record.descriptor.sessionID,
                projectPath: projectPath
            )
        }

        let rawTitle = record.summary.title.isEmpty ? "Fork" : "\(record.summary.title) fork"
        let windowTitle = ArchivedAgentsWire.bounded(rawTitle, limit: ArchivedAgentsWire.maxTitleChars)
        return try await launchInRoom(record, windowTitle, launch, true)
    }

    /// Reconstructs a non-sensitive locating `AgentResumeInvocation` from a stored
    /// `AgentResumeDescriptor`, honoring non-default configuration roots across all native plugins.
    package static func locatingInvocation(from descriptor: AgentResumeDescriptor) -> AgentResumeInvocation? {
        var roots = descriptor.configurationRoots ?? [:]
        if !descriptor.configurationRoot.isEmpty {
            switch descriptor.pluginID {
            case "claude-code":
                if !descriptor.usesDefaultConfiguration, roots["CLAUDE_CONFIG_DIR"] == nil {
                    roots["CLAUDE_CONFIG_DIR"] = descriptor.configurationRoot
                }
            case "codex":
                if roots["CODEX_HOME"] == nil {
                    roots["CODEX_HOME"] = descriptor.configurationRoot
                }
            case "traex":
                if roots["TRAE_HOME"] == nil {
                    roots["TRAE_HOME"] = descriptor.configurationRoot
                }
            case "antigravity":
                if !descriptor.usesDefaultConfiguration, roots["ANTIGRAVITY_GEMINI_DIR"] == nil {
                    roots["ANTIGRAVITY_GEMINI_DIR"] = descriptor.configurationRoot
                }
            case "pi":
                if !descriptor.usesDefaultConfiguration, roots["PI_CODING_AGENT_DIR"] == nil {
                    roots["PI_CODING_AGENT_DIR"] = descriptor.configurationRoot
                }
            case "opencode":
                if !descriptor.usesDefaultConfiguration, roots["OPENCODE_CONFIG_DIR"] == nil, roots["XDG_CONFIG_HOME"] == nil {
                    roots["OPENCODE_CONFIG_DIR"] = descriptor.configurationRoot
                }
            default:
                break
            }
        }
        if descriptor.pluginID == "pi", roots["PI_CODING_AGENT_SESSION_DIR"] == nil {
            if let sessionDir = Self.extractOptionValue("--session-dir", from: descriptor.arguments), sessionDir.hasPrefix("/") {
                roots["PI_CODING_AGENT_SESSION_DIR"] = sessionDir
            }
        }

        let resolvedExecutable = descriptor.executable?.trimmingCharacters(in: .whitespacesAndNewlines)
        let executable: String = if let resolvedExecutable, !resolvedExecutable.isEmpty {
            resolvedExecutable
        } else {
            defaultExecutableName(for: descriptor.pluginID)
        }

        guard !executable.isEmpty || !roots.isEmpty || !descriptor.arguments.isEmpty || descriptor.providerID != nil else {
            return nil
        }

        return AgentResumeInvocation(
            executable: executable,
            arguments: descriptor.arguments,
            configurationRoots: roots,
            providerID: descriptor.providerID,
            version: descriptor.cliVersion,
            processVersion: descriptor.sourceProcessVersion
        )
    }

    private static func extractOptionValue(_ flag: String, from arguments: [String]) -> String? {
        let prefix = flag + "="
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if arg == flag {
                let nextIndex = index + 1
                if nextIndex < arguments.count {
                    return arguments[nextIndex]
                }
                return nil
            }
            if arg.hasPrefix(prefix) {
                return String(arg.dropFirst(prefix.count))
            }
            index += 1
        }
        return nil
    }

    private static func defaultExecutableName(for pluginID: String) -> String {
        switch pluginID {
        case "claude-code": "claude"
        case "codex": "codex"
        case "traex": "traex"
        case "antigravity": "agy"
        case "pi": "pi"
        case "opencode": "opencode"
        default: ""
        }
    }

    private func recordCompleted(
        _ map: inout [UUID: CachedOperation],
        order: inout [UUID],
        requestID: UUID
    ) {
        order.append(requestID)
        while order.count > Self.maxCachedOperations {
            map.removeValue(forKey: order.removeFirst())
        }
    }
}

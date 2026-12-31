#if os(macOS)
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Foundation
    import Logging
    import Observation
    import os

    // MARK: - Models

    public enum SwiftBuildJobState: String, Codable, Sendable, Equatable {
        case queued
        case running
        case succeeded
        case failed
        case cancelled

        public var isTerminal: Bool {
            switch self {
            case .succeeded,
                 .failed,
                 .cancelled:
                true
            case .queued,
                 .running:
                false
            }
        }
    }

    public enum SwiftBuildCompilerJobsSource: String, Codable, Sendable, Equatable {
        case auto
        case configured
        case jobOverride = "job_override"
    }

    public struct SwiftBuildLeaseHolder: Sendable, Equatable {
        public let processID: Int32
        public let runtimeID: String

        public init(processID: Int32, runtimeID: String) {
            self.processID = processID
            self.runtimeID = runtimeID
        }

        /// Matches ONLY the exact CLI process holding the lease (never a parent shell or sibling).
        public func matchesExact(_ peer: PluginIngressPeer) -> Bool {
            guard let leaf = peer.processes.first else { return false }
            return leaf.processID == processID && leaf.runtimeID == runtimeID
        }

        /// Matches genuine descendant processes spawned beneath this lease holder
        /// (never sibling processes launched by the same Agent or shell).
        public func isStrictAncestor(of peer: PluginIngressPeer) -> Bool {
            peer.processes.dropFirst().contains {
                $0.processID == processID && $0.runtimeID == runtimeID
            }
        }
    }

    public enum SwiftBuildJobOwner: Sendable, Equatable {
        case agent(processID: Int32, runtimeID: String)
        case agentPaneShell(processID: Int32, runtimeID: String)
        case localCaller(
            processID: Int32,
            runtimeID: String,
            parentProcessID: Int32?,
            parentRuntimeID: String?,
            callerSessionID: Int32? = nil,
            terminalLeaderProcessID: Int32? = nil,
            terminalLeaderRuntimeID: String? = nil,
            terminalControllingTTY: UInt32? = nil
        )
        case localOperator

        public var kindLabel: String {
            switch self {
            case .agent,
                 .agentPaneShell:
                "agent"
            case .localCaller,
                 .localOperator:
                "operator"
            }
        }

        public func matches(peer: PluginIngressPeer, snapshot: ManagedAgentProcessSnapshot) -> Bool {
            switch self {
            case let .agent(processID, runtimeID):
                return peer.contains(processID: processID, runtimeID: runtimeID)
            case let .agentPaneShell(processID, runtimeID):
                return peer.contains(processID: processID, runtimeID: runtimeID)
            case let .localCaller(
                processID,
                runtimeID,
                parentProcessID,
                parentRuntimeID,
                callerSessionID,
                terminalLeaderProcessID,
                terminalLeaderRuntimeID,
                terminalControllingTTY
            ):
                guard !snapshot.intersects(peer) else { return false }
                // P2-8: Self-identity exception applies ONLY to the exact leaf acquiring process
                // (`peer.processes.first`); descendants (including those that call `setsid()`)
                // MUST pass the terminal-session check below.
                if
                    let caller = peer.processes.first,
                    caller.processID == processID,
                    caller.runtimeID == runtimeID {
                    return true
                }
                // P2-8: When the build originated inside a real controlling terminal session,
                // cancel authorization requires the caller ITSELF to belong to the exact same
                // kernel-verified terminal session leader & TTY (a detached `setsid()` child or
                // separate PTY sharing only an ancestor shell MUST NOT match).
                if let terminalLeaderProcessID, let terminalLeaderRuntimeID {
                    guard
                        let callerLeader = peer.controllingTerminalLeader,
                        callerLeader.processID == terminalLeaderProcessID,
                        callerLeader.runtimeID == terminalLeaderRuntimeID else {
                        return false
                    }
                    if let terminalControllingTTY, callerLeader.controllingTTY != terminalControllingTTY {
                        return false
                    }
                    return true
                }
                // Headless/non-TTY fallback: allow same non-detached immediate parent only when
                // the caller did not attach to a different terminal or start a new session.
                if
                    let parentProcessID,
                    let parentRuntimeID,
                    peer.controllingTerminalLeader == nil,
                    peer.contains(processID: parentProcessID, runtimeID: parentRuntimeID) {
                    if let callerSessionID, peer.processes.first?.sessionID != callerSessionID {
                        return false
                    }
                    return true
                }
                return false
            case .localOperator:
                return !snapshot.intersects(peer)
            }
        }
    }

    public struct SwiftBuildQueueConfiguration: Sendable, Equatable {
        public let maxConcurrentJobs: Int
        /// `0` means Auto (`max(1, hostProcessorCount / maxConcurrentJobs)`).
        /// Positive values pin a fixed per-job compiler parallelism recommendation.
        public let configuredCompilerJobs: Int
        public let hostProcessorCount: Int

        public init(
            maxConcurrentJobs: Int,
            configuredCompilerJobs: Int,
            hostProcessorCount: Int = SwiftBuildCommandPlanner.defaultHostProcessorCount()
        ) {
            let cores = max(1, hostProcessorCount)
            self.hostProcessorCount = cores
            self.maxConcurrentJobs = max(1, min(maxConcurrentJobs, cores))
            self.configuredCompilerJobs = max(0, min(configuredCompilerJobs, cores))
        }

        public var effectiveCompilerJobs: Int {
            SwiftBuildCommandPlanner.effectiveCompilerJobs(
                hostCores: hostProcessorCount,
                maxConcurrentJobs: maxConcurrentJobs,
                configuredCompilerJobs: configuredCompilerJobs
            )
        }

        public var compilerJobsModeLabel: String {
            configuredCompilerJobs == 0 ? "auto" : "fixed"
        }

        public func toJSONObject() -> [String: JSONValue] {
            [
                "max_parallel": .int(maxConcurrentJobs),
                "compiler_jobs": configuredCompilerJobs == 0 ? .string("auto") : .int(configuredCompilerJobs),
                "compiler_jobs_mode": .string(compilerJobsModeLabel),
                "effective_compiler_jobs": .int(effectiveCompilerJobs),
                "host_processor_count": .int(hostProcessorCount),
                "parallelism_note": .string("Controls build concurrency slots and recommended -j / -jobs passed to locally executed build commands."),
            ]
        }
    }

    public struct SwiftBuildJobRecord: Identifiable, Sendable, Equatable {
        public let id: UUID
        public let sequence: UInt64
        public let label: String
        public let tool: String?
        public let workingDirectory: String
        public let workspaceKey: String
        public let owner: SwiftBuildJobOwner
        public let holder: SwiftBuildLeaseHolder?
        public let requestedCompilerJobs: Int?
        public let effectiveCompilerJobs: Int?
        public let compilerJobsSource: SwiftBuildCompilerJobsSource?
        public let state: SwiftBuildJobState
        public let submittedAt: Date
        public let startedAt: Date?
        public let finishedAt: Date?
        public let exitCode: Int32?
        public let cancellationReason: String?

        public func toJSONObject(queuePosition: Int? = nil) -> [String: JSONValue] {
            let iso = ISO8601DateFormatter()
            var obj: [String: JSONValue] = [
                "id": .string(id.uuidString),
                "sequence": .int(Int(sequence)),
                "label": .string(label),
                "cwd": .string(workingDirectory),
                "workspace_key": .string(workspaceKey),
                "owner_kind": .string(owner.kindLabel),
                "state": .string(state.rawValue),
                "submitted_at": .string(iso.string(from: submittedAt)),
            ]
            if let tool, !tool.isEmpty {
                obj["tool"] = .string(tool)
            }
            if let requestedCompilerJobs {
                obj["requested_compiler_jobs"] = .int(requestedCompilerJobs)
            }
            if let effectiveCompilerJobs {
                obj["effective_compiler_jobs"] = .int(effectiveCompilerJobs)
            }
            if let compilerJobsSource {
                obj["compiler_jobs_source"] = .string(compilerJobsSource.rawValue)
            }
            if let startedAt {
                obj["started_at"] = .string(iso.string(from: startedAt))
            }
            if let finishedAt {
                obj["finished_at"] = .string(iso.string(from: finishedAt))
            }
            if let exitCode {
                obj["exit_code"] = .int(Int(exitCode))
            }
            if let cancellationReason {
                obj["cancellation_reason"] = .string(cancellationReason)
            }
            if let queuePosition {
                obj["queue_position"] = .int(queuePosition)
            }
            return obj
        }
    }

    public struct SwiftBuildQueueSnapshot: Sendable, Equatable {
        public let configuration: SwiftBuildQueueConfiguration
        public let runningJobs: [SwiftBuildJobRecord]
        public let queuedJobs: [SwiftBuildJobRecord]
        public let recentCompletedJobs: [SwiftBuildJobRecord]

        public var unfinishedCount: Int {
            runningJobs.count + queuedJobs.count
        }
    }

    public enum SwiftBuildQueueError: Error, LocalizedError, Sendable, Equatable {
        case invalidWorkingDirectory(String)
        case invalidConfiguration(String)
        case jobNotFound(String)
        case hostShuttingDown

        public var code: String {
            switch self {
            case .invalidWorkingDirectory,
                 .invalidConfiguration:
                "invalid_params"
            case .jobNotFound:
                "not_found"
            case .hostShuttingDown:
                "host_shutting_down"
            }
        }

        public var errorDescription: String? {
            switch self {
            case let .invalidWorkingDirectory(msg),
                 let .invalidConfiguration(msg),
                 let .jobNotFound(msg):
                msg
            case .hostShuttingDown:
                "CtrlX is shutting down and is no longer accepting new build slot requests."
            }
        }
    }

    public enum SwiftBuildLeaseEvent: Sendable, Equatable {
        case granted(SwiftBuildJobRecord)
        case cancelRequested(jobID: UUID, reason: String)
        case cancelled(SwiftBuildJobRecord)
    }

    public struct SwiftBuildLeaseHandle: Sendable {
        public let job: SwiftBuildJobRecord
        public let queuePosition: Int?
        public let stream: AsyncStream<SwiftBuildLeaseEvent>
        public let releaseOnDisconnect: @Sendable () async -> Void
    }

    public enum SwiftBuildAcquireResult: Sendable {
        case leased(SwiftBuildLeaseHandle)
        case nestedPassthrough(
            parentJobID: UUID,
            effectiveCompilerJobs: Int,
            compilerJobsSource: SwiftBuildCompilerJobsSource
        )
    }

    // MARK: - Parallelism & Workspace Key Helpers

    public enum SwiftBuildCommandPlanner {
        public static func defaultHostProcessorCount() -> Int {
            max(1, ProcessInfo.processInfo.activeProcessorCount)
        }

        public static func effectiveCompilerJobs(
            hostCores: Int,
            maxConcurrentJobs: Int,
            configuredCompilerJobs: Int,
            jobOverride: Int? = nil
        ) -> (value: Int, source: SwiftBuildCompilerJobsSource) {
            let cores = max(1, hostCores)
            if let jobOverride {
                return (max(1, min(jobOverride, cores)), .jobOverride)
            }
            if configuredCompilerJobs > 0 {
                return (max(1, min(configuredCompilerJobs, cores)), .configured)
            }
            let slots = max(1, min(maxConcurrentJobs, cores))
            return (max(1, cores / slots), .auto)
        }

        public static func effectiveCompilerJobs(
            hostCores: Int,
            maxConcurrentJobs: Int,
            configuredCompilerJobs: Int
        ) -> Int {
            effectiveCompilerJobs(
                hostCores: hostCores,
                maxConcurrentJobs: maxConcurrentJobs,
                configuredCompilerJobs: configuredCompilerJobs,
                jobOverride: nil
            ).value
        }

        /// Canonicalizes a working directory and derives a stable workspace exclusivity key:
        /// explicit `override` wins; otherwise climbs to the nearest `.git` directory or
        /// Git worktree `.git` file (giving each worktree its own key), falling back to the
        /// canonical working directory.
        public static func resolveWorkspace(
            workingDirectory: String,
            override: String? = nil
        ) throws -> (canonicalCWD: String, workspaceKey: String) {
            let trimmedCWD = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmedCWD.hasPrefix("/") else {
                throw SwiftBuildQueueError.invalidWorkingDirectory("Working directory must be an absolute path: '\(workingDirectory)'.")
            }
            let expandedURL = URL(fileURLWithPath: trimmedCWD).standardizedFileURL
            let canonicalURL: URL
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expandedURL.path, isDirectory: &isDir) {
                guard isDir.boolValue else {
                    throw SwiftBuildQueueError.invalidWorkingDirectory("Working directory is not a directory: '\(workingDirectory)'.")
                }
                canonicalURL = expandedURL.resolvingSymlinksInPath().standardizedFileURL
            } else {
                canonicalURL = expandedURL
            }

            if let override {
                let trimmedKey = override.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedKey.isEmpty else {
                    throw SwiftBuildQueueError.invalidConfiguration("workspace_key cannot be empty.")
                }
                return (canonicalURL.path, trimmedKey)
            }

            var probe = canonicalURL
            let fm = FileManager.default
            while true {
                let gitMarker = probe.appendingPathComponent(".git")
                if fm.fileExists(atPath: gitMarker.path) {
                    return (canonicalURL.path, probe.path)
                }
                let parent = probe.deletingLastPathComponent()
                if parent.path == probe.path {
                    break
                }
                probe = parent
            }
            return (canonicalURL.path, canonicalURL.path)
        }

        public static func sanitizeToolName(_ rawTool: String?) -> String? {
            guard let rawTool else { return nil }
            let trimmed = rawTool.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let base = URL(fileURLWithPath: trimmed).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty, base != ".", base != ".." else { return nil }
            return base.count > 64 ? String(base.prefix(64)) : base
        }

        public static func defaultLabel(tool: String?, workingDirectory: String) -> String {
            if let sanitized = sanitizeToolName(tool) {
                return sanitized
            }
            let folder = URL(fileURLWithPath: workingDirectory).lastPathComponent
            return folder.isEmpty ? "build" : "build (\(folder))"
        }
    }

    // MARK: - Live UI Monitor (MV @Observable, No ViewModel)

    @MainActor
    @Observable
    public final class SwiftBuildQueueMonitor {
        public private(set) var configuration: SwiftBuildQueueConfiguration
        public private(set) var runningJobs: [SwiftBuildJobRecord] = []
        public private(set) var queuedJobs: [SwiftBuildJobRecord] = []
        public private(set) var recentCompletedJobs: [SwiftBuildJobRecord] = []

        public init(
            configuration: SwiftBuildQueueConfiguration = SwiftBuildQueueConfiguration(
                maxConcurrentJobs: 1,
                configuredCompilerJobs: 0
            )
        ) {
            self.configuration = configuration
        }

        public var unfinishedCount: Int {
            runningJobs.count + queuedJobs.count
        }

        public func apply(_ snapshot: SwiftBuildQueueSnapshot) {
            configuration = snapshot.configuration
            runningJobs = snapshot.runningJobs
            queuedJobs = snapshot.queuedJobs
            recentCompletedJobs = snapshot.recentCompletedJobs
        }
    }

    // MARK: - Lightweight Host Build-Slot Coordinator Actor

    /// Pure in-memory concurrency & workspace-FIFO coordinator.
    /// The Host never spawns build processes or stores build logs: each CLI holds a
    /// live Unix-socket lease while running its command locally in the caller's own
    /// process tree, and disconnecting automatically releases the slot.
    public actor SwiftBuildQueueService {
        public static let defaultMaxRetainedCompletedJobs = 100

        private struct MutableLease {
            package let id: UUID
            package let sequence: UInt64
            package let label: String
            package let tool: String?
            package let workingDirectory: String
            package let workspaceKey: String
            package let owner: SwiftBuildJobOwner
            package let holder: SwiftBuildLeaseHolder?
            package let requestedCompilerJobs: Int?
            package let submittedAt: Date
            package var continuation: AsyncStream<SwiftBuildLeaseEvent>.Continuation?
            package var effectiveCompilerJobs: Int?
            package var compilerJobsSource: SwiftBuildCompilerJobsSource?
            package var state: SwiftBuildJobState = .queued
            package var startedAt: Date?
            package var finishedAt: Date?
            package var exitCode: Int32?
            package var cancellationReason: String?
            package var cancelRequested = false

            package func record() -> SwiftBuildJobRecord {
                SwiftBuildJobRecord(
                    id: id,
                    sequence: sequence,
                    label: label,
                    tool: tool,
                    workingDirectory: workingDirectory,
                    workspaceKey: workspaceKey,
                    owner: owner,
                    holder: holder,
                    requestedCompilerJobs: requestedCompilerJobs,
                    effectiveCompilerJobs: effectiveCompilerJobs,
                    compilerJobsSource: compilerJobsSource,
                    state: state,
                    submittedAt: submittedAt,
                    startedAt: startedAt,
                    finishedAt: finishedAt,
                    exitCode: exitCode,
                    cancellationReason: cancellationReason
                )
            }
        }

        private struct SyncGuardState {
            package var runningCount = 0
            package var queuedCount = 0
            package var isAdmissionClosed = false
        }

        private let maxRetainedCompletedJobs: Int
        private let onSnapshotChanged: (@MainActor @Sendable (SwiftBuildQueueSnapshot) -> Void)?
        private let logger = Logger(label: "com.jicezeng.ctrlx.buildqueue")
        private let syncGuard = OSAllocatedUnfairLock(initialState: SyncGuardState())

        private var configuration: SwiftBuildQueueConfiguration
        private var nextSequence: UInt64 = 0
        private var leases: [UUID: MutableLease] = [:]
        private var queuedOrder: [UUID] = []
        private var runningLeaseIDs: Set<UUID> = []
        private var activeWorkspaces: Set<String> = []
        private var completedOrder: [UUID] = []
        private var hasExecutedShutdown = false

        public init(
            maxConcurrentJobs: Int = 1,
            configuredCompilerJobs: Int = 0,
            hostProcessorCount: Int = SwiftBuildCommandPlanner.defaultHostProcessorCount(),
            maxRetainedCompletedJobs: Int = defaultMaxRetainedCompletedJobs,
            onSnapshotChanged: (@MainActor @Sendable (SwiftBuildQueueSnapshot) -> Void)? = nil
        ) {
            self.configuration = SwiftBuildQueueConfiguration(
                maxConcurrentJobs: maxConcurrentJobs,
                configuredCompilerJobs: configuredCompilerJobs,
                hostProcessorCount: hostProcessorCount
            )
            self.maxRetainedCompletedJobs = max(1, maxRetainedCompletedJobs)
            self.onSnapshotChanged = onSnapshotChanged
        }

        // MARK: - Synchronous Installer/Shutdown Guards

        public nonisolated func installerQuitRejectionReason() -> String? {
            syncGuard.withLock { state in
                let total = state.runningCount + state.queuedCount
                guard total > 0 else { return nil }
                return "Swift build queue has \(total) active build slot(s) (\(state.runningCount) running, \(state.queuedCount) queued)."
            }
        }

        /// Atomically checks whether the build queue is idle for an installer-initiated
        /// Quit request and, if idle, closes new lease admission under the same lock.
        public nonisolated func tryBeginInstallerQuitShutdown() -> String? {
            syncGuard.withLock { state in
                if state.isAdmissionClosed {
                    return nil
                }
                let total = state.runningCount + state.queuedCount
                guard total == 0 else {
                    return "Swift build queue has \(total) active build slot(s) (\(state.runningCount) running, \(state.queuedCount) queued)."
                }
                state.isAdmissionClosed = true
                return nil
            }
        }

        public nonisolated func beginShutdownAdmissionStop() {
            syncGuard.withLock { $0.isAdmissionClosed = true }
        }

        // MARK: - Configuration

        public func currentConfiguration() -> SwiftBuildQueueConfiguration {
            configuration
        }

        public func updateConfiguration(
            maxConcurrentJobs: Int? = nil,
            configuredCompilerJobs: Int? = nil
        ) -> SwiftBuildQueueConfiguration {
            if let maxConcurrentJobs, maxConcurrentJobs < 1 {
                return configuration
            }
            if let configuredCompilerJobs, configuredCompilerJobs < 0 {
                return configuration
            }
            let nextMax = maxConcurrentJobs ?? configuration.maxConcurrentJobs
            let nextCompiler = configuredCompilerJobs ?? configuration.configuredCompilerJobs
            configuration = SwiftBuildQueueConfiguration(
                maxConcurrentJobs: nextMax,
                configuredCompilerJobs: nextCompiler,
                hostProcessorCount: configuration.hostProcessorCount
            )
            scheduleEligibleLeasesLocked(skippingGrantEventFor: nil)
            publishSnapshot()
            return configuration
        }

        // MARK: - Lease Acquisition, Release & Cancellation

        public func acquire(
            workingDirectory: String,
            workspaceKey: String? = nil,
            tool: String? = nil,
            label: String? = nil,
            requestedCompilerJobs: Int? = nil,
            owner: SwiftBuildJobOwner = .localOperator,
            holder: SwiftBuildLeaseHolder? = nil,
            peer: PluginIngressPeer? = nil
        ) throws -> SwiftBuildAcquireResult {
            if let requestedCompilerJobs, requestedCompilerJobs < 1 {
                throw SwiftBuildQueueError.invalidConfiguration("compiler_jobs override must be >= 1.")
            }
            let resolved = try SwiftBuildCommandPlanner.resolveWorkspace(
                workingDirectory: workingDirectory,
                override: workspaceKey
            )

            // P1-1: Match ONLY strict descendants of an actively running lease's exact CLI holder
            // process so sibling parallel builds from the same Agent or shell still queue normally.
            if let peer {
                for runningID in runningLeaseIDs {
                    if
                        let parent = leases[runningID],
                        let parentHolder = parent.holder,
                        parentHolder.isStrictAncestor(of: peer) {
                        let computed: (value: Int, source: SwiftBuildCompilerJobsSource)
                        if let requestedCompilerJobs {
                            computed = SwiftBuildCommandPlanner.effectiveCompilerJobs(
                                hostCores: configuration.hostProcessorCount,
                                maxConcurrentJobs: configuration.maxConcurrentJobs,
                                configuredCompilerJobs: configuration.configuredCompilerJobs,
                                jobOverride: requestedCompilerJobs
                            )
                        } else if let inherited = parent.effectiveCompilerJobs {
                            computed = (inherited, parent.compilerJobsSource ?? .auto)
                        } else {
                            computed = SwiftBuildCommandPlanner.effectiveCompilerJobs(
                                hostCores: configuration.hostProcessorCount,
                                maxConcurrentJobs: configuration.maxConcurrentJobs,
                                configuredCompilerJobs: configuration.configuredCompilerJobs,
                                jobOverride: nil
                            )
                        }
                        return .nestedPassthrough(
                            parentJobID: parent.id,
                            effectiveCompilerJobs: computed.value,
                            compilerJobsSource: computed.source
                        )
                    }
                }
            }

            let sanitizedTool = SwiftBuildCommandPlanner.sanitizeToolName(tool)
            let trimmedLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
            let boundedLabel: String? = if let trimmedLabel, !trimmedLabel.isEmpty {
                trimmedLabel.count > 120 ? String(trimmedLabel.prefix(117)) + "..." : trimmedLabel
            } else {
                nil
            }
            let displayLabel = boundedLabel
                ?? SwiftBuildCommandPlanner.defaultLabel(tool: sanitizedTool, workingDirectory: resolved.canonicalCWD)

            let admitted = syncGuard.withLock { state -> Bool in
                guard !state.isAdmissionClosed else { return false }
                state.queuedCount += 1
                return true
            }
            guard admitted else {
                throw SwiftBuildQueueError.hostShuttingDown
            }

            nextSequence &+= 1
            let leaseID = UUID()
            var capturedContinuation: AsyncStream<SwiftBuildLeaseEvent>.Continuation?
            let stream = AsyncStream<SwiftBuildLeaseEvent>(bufferingPolicy: .bufferingNewest(32)) { continuation in
                capturedContinuation = continuation
            }

            let lease = MutableLease(
                id: leaseID,
                sequence: nextSequence,
                label: displayLabel,
                tool: sanitizedTool,
                workingDirectory: resolved.canonicalCWD,
                workspaceKey: resolved.workspaceKey,
                owner: owner,
                holder: holder,
                requestedCompilerJobs: requestedCompilerJobs,
                submittedAt: Date(),
                continuation: capturedContinuation
            )
            leases[leaseID] = lease
            queuedOrder.append(leaseID)
            updateSyncCounts()

            // If a slot is already free, grant immediately inside the initial handshake
            // without duplicating a `.granted` event onto the stream.
            scheduleEligibleLeasesLocked(skippingGrantEventFor: leaseID)
            publishSnapshot()

            let finalRecord = leases[leaseID]?.record() ?? lease.record()
            let position = queuePosition(for: leaseID)
            return .leased(SwiftBuildLeaseHandle(
                job: finalRecord,
                queuePosition: position,
                stream: stream,
                releaseOnDisconnect: { [weak self] in
                    guard let self else { return }
                    _ = await self.release(
                        jobID: leaseID,
                        exitCode: nil,
                        reportedState: nil,
                        reason: "client_disconnected"
                    )
                }
            ))
        }

        @discardableResult
        public func release(
            jobID: UUID,
            exitCode: Int32? = nil,
            reportedState: SwiftBuildJobState? = nil,
            reason: String? = nil
        ) -> (job: SwiftBuildJobRecord, alreadyTerminal: Bool)? {
            guard var lease = leases[jobID] else { return nil }
            if lease.state.isTerminal {
                return (lease.record(), true)
            }

            let wasRunning = lease.state == .running
            if wasRunning {
                runningLeaseIDs.remove(jobID)
                activeWorkspaces.remove(lease.workspaceKey)
            } else {
                queuedOrder.removeAll { $0 == jobID }
            }

            lease.finishedAt = Date()
            lease.exitCode = exitCode
            if lease.cancelRequested || reportedState == .cancelled {
                lease.state = .cancelled
                if lease.cancellationReason == nil {
                    lease.cancellationReason = reason ?? "cancelled"
                }
            } else if !wasRunning {
                lease.state = .cancelled
                lease.cancellationReason = reason ?? "client_disconnected"
            } else if let reportedState, reportedState.isTerminal {
                lease.state = reportedState
                if reportedState == .cancelled, lease.cancellationReason == nil {
                    lease.cancellationReason = reason
                }
            } else if let exitCode {
                lease.state = exitCode == 0 ? .succeeded : .failed
            } else {
                lease.state = .cancelled
                lease.cancellationReason = reason ?? "client_disconnected"
            }

            let continuation = lease.continuation
            lease.continuation = nil
            leases[jobID] = lease
            continuation?.finish()

            appendCompletedAndPrune(jobID)
            updateSyncCounts()
            scheduleEligibleLeasesLocked(skippingGrantEventFor: nil)
            publishSnapshot()
            return (lease.record(), false)
        }

        public func cancel(
            jobID: UUID,
            reason: String = "user_cancelled"
        ) throws -> (job: SwiftBuildJobRecord, alreadyTerminal: Bool) {
            guard var lease = leases[jobID] else {
                throw SwiftBuildQueueError.jobNotFound("Unknown build lease '\(jobID.uuidString)'.")
            }
            if lease.state.isTerminal {
                return (lease.record(), true)
            }
            if lease.state == .queued {
                queuedOrder.removeAll { $0 == jobID }
                lease.state = .cancelled
                lease.finishedAt = Date()
                lease.cancellationReason = reason
                let continuation = lease.continuation
                lease.continuation = nil
                leases[jobID] = lease
                appendCompletedAndPrune(jobID)
                updateSyncCounts()
                let record = lease.record()
                continuation?.yield(.cancelled(record))
                continuation?.finish()
                publishSnapshot()
                return (record, false)
            }

            // Running lease: signal the owning CLI to terminate its local child process
            // group; keep the workspace slot reserved until the CLI releases or disconnects.
            lease.cancelRequested = true
            lease.cancellationReason = reason
            leases[jobID] = lease
            lease.continuation?.yield(.cancelRequested(jobID: jobID, reason: reason))
            publishSnapshot()
            return (lease.record(), false)
        }

        // MARK: - Queries & Cleanup

        public func job(id: UUID) -> (job: SwiftBuildJobRecord, queuePosition: Int?)? {
            guard let lease = leases[id] else { return nil }
            return (lease.record(), queuePosition(for: id))
        }

        public func snapshot() -> SwiftBuildQueueSnapshot {
            let running = runningLeaseIDs
                .compactMap { leases[$0]?.record() }
                .sorted { $0.sequence < $1.sequence }
            let queued = queuedOrder.compactMap { leases[$0]?.record() }
            let completed = completedOrder.reversed().compactMap { leases[$0]?.record() }
            return SwiftBuildQueueSnapshot(
                configuration: configuration,
                runningJobs: running,
                queuedJobs: queued,
                recentCompletedJobs: completed
            )
        }

        public func clearCompleted() -> Int {
            let removed = completedOrder
            completedOrder.removeAll()
            for id in removed {
                leases.removeValue(forKey: id)
            }
            publishSnapshot()
            return removed.count
        }

        // MARK: - Shutdown

        /// Closes admission, cancels waiting leases immediately, and closes running
        /// lease streams without requesting cancellation of already-running local builds.
        public func shutdown() async {
            syncGuard.withLock { $0.isAdmissionClosed = true }
            guard !hasExecutedShutdown else { return }
            hasExecutedShutdown = true

            let now = Date()
            let queued = queuedOrder
            queuedOrder.removeAll()
            for id in queued {
                guard var lease = leases[id], lease.state == .queued else { continue }
                lease.state = .cancelled
                lease.finishedAt = now
                lease.cancellationReason = "host_shutdown"
                let continuation = lease.continuation
                lease.continuation = nil
                leases[id] = lease
                appendCompletedAndPrune(id)
                let record = lease.record()
                continuation?.yield(.cancelled(record))
                continuation?.finish()
            }

            let running = Array(runningLeaseIDs)
            for id in running {
                guard var lease = leases[id] else { continue }
                let continuation = lease.continuation
                lease.continuation = nil
                leases[id] = lease
                continuation?.finish()
            }

            updateSyncCounts()
            publishSnapshot()
            logger.debug("Swift build queue coordinator shut down cleanly")
        }

        // MARK: - Atomic Scheduling

        private func scheduleEligibleLeasesLocked(skippingGrantEventFor immediateLeaseID: UUID?) {
            guard !syncGuard.withLock({ $0.isAdmissionClosed }) else { return }

            while runningLeaseIDs.count < configuration.maxConcurrentJobs {
                var selectedIndex: Int?
                for (index, candidateID) in queuedOrder.enumerated() {
                    guard let candidate = leases[candidateID] else { continue }
                    if !activeWorkspaces.contains(candidate.workspaceKey) {
                        selectedIndex = index
                        break
                    }
                }
                guard let index = selectedIndex else { break }

                let leaseID = queuedOrder.remove(at: index)
                guard var lease = leases[leaseID] else { continue }

                activeWorkspaces.insert(lease.workspaceKey)
                runningLeaseIDs.insert(leaseID)

                let computed = SwiftBuildCommandPlanner.effectiveCompilerJobs(
                    hostCores: configuration.hostProcessorCount,
                    maxConcurrentJobs: configuration.maxConcurrentJobs,
                    configuredCompilerJobs: configuration.configuredCompilerJobs,
                    jobOverride: lease.requestedCompilerJobs
                )
                lease.state = .running
                lease.startedAt = Date()
                lease.effectiveCompilerJobs = computed.value
                lease.compilerJobsSource = computed.source
                leases[leaseID] = lease
                updateSyncCounts()

                if leaseID != immediateLeaseID {
                    lease.continuation?.yield(.granted(lease.record()))
                }
            }
        }

        private func queuePosition(for leaseID: UUID) -> Int? {
            queuedOrder.firstIndex(of: leaseID).map { $0 + 1 }
        }

        private func updateSyncCounts() {
            let running = runningLeaseIDs.count
            let queued = queuedOrder.count
            syncGuard.withLock { state in
                state.runningCount = running
                state.queuedCount = queued
            }
        }

        private func appendCompletedAndPrune(_ leaseID: UUID) {
            completedOrder.append(leaseID)
            while completedOrder.count > maxRetainedCompletedJobs {
                let evictedID = completedOrder.removeFirst()
                leases.removeValue(forKey: evictedID)
            }
        }

        private func publishSnapshot() {
            guard let onSnapshotChanged else { return }
            let snap = snapshot()
            Task { @MainActor in
                onSnapshotChanged(snap)
            }
        }
    }
#endif

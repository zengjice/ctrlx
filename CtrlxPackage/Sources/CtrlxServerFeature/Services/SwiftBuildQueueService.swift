#if os(macOS)
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Darwin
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
        case explicitArgument = "explicit_arg"
    }

    public enum SwiftBuildTool: String, Codable, Sendable, Equatable {
        case swift
        case xcodebuild
        case swiftc
    }

    public enum SwiftBuildJobOwner: Sendable, Equatable {
        case agent(processID: Int32, runtimeID: String)
        case agentPaneShell(processID: Int32, runtimeID: String)
        case localCaller(
            processID: Int32,
            runtimeID: String,
            parentProcessID: Int32?,
            parentRuntimeID: String?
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
            case let .localCaller(processID, runtimeID, parentProcessID, parentRuntimeID):
                guard !snapshot.intersects(peer) else { return false }
                if peer.contains(processID: processID, runtimeID: runtimeID) {
                    return true
                }
                if
                    let parentProcessID,
                    let parentRuntimeID,
                    peer.contains(processID: parentProcessID, runtimeID: parentRuntimeID) {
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
        /// Positive values pin a fixed per-job tool parallelism value.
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
                "parallelism_note": .string("-j / -jobs controls swift/xcodebuild/swiftc build tool parallelism; individual subprocess internals may spawn additional threads."),
            ]
        }
    }

    public struct SwiftBuildJobRecord: Identifiable, Sendable, Equatable {
        public let id: UUID
        public let sequence: UInt64
        public let label: String
        public let tool: SwiftBuildTool
        public let command: [String]
        public let effectiveCommand: [String]?
        public let workingDirectory: String
        public let workspaceKey: String
        public let owner: SwiftBuildJobOwner
        public let requestedCompilerJobs: Int?
        public let effectiveCompilerJobs: Int?
        public let compilerJobsSource: SwiftBuildCompilerJobsSource?
        public let state: SwiftBuildJobState
        public let submittedAt: Date
        public let startedAt: Date?
        public let finishedAt: Date?
        public let exitCode: Int32?
        public let processID: Int32?
        public let logPath: String
        public let logBytes: Int
        public let logTruncated: Bool
        public let logError: String?
        public let errorMessage: String?
        public let cancellationReason: String?

        public func toJSONObject(queuePosition: Int? = nil) -> [String: JSONValue] {
            let iso = ISO8601DateFormatter()
            var obj: [String: JSONValue] = [
                "id": .string(id.uuidString),
                "sequence": .int(Int(sequence)),
                "label": .string(label),
                "tool": .string(tool.rawValue),
                "command": .array(command.map(JSONValue.string)),
                "cwd": .string(workingDirectory),
                "workspace_key": .string(workspaceKey),
                "owner_kind": .string(owner.kindLabel),
                "state": .string(state.rawValue),
                "submitted_at": .string(iso.string(from: submittedAt)),
                "log_path": .string(logPath),
                "log_bytes": .int(logBytes),
                "log_truncated": .bool(logTruncated),
            ]
            if let effectiveCommand {
                obj["effective_command"] = .array(effectiveCommand.map(JSONValue.string))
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
            if let processID {
                obj["pid"] = .int(Int(processID))
            }
            if let errorMessage {
                obj["error"] = .string(errorMessage)
            }
            if let logError {
                obj["log_error"] = .string(logError)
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
        case invalidCommand(String)
        case invalidWorkingDirectory(String)
        case invalidConfiguration(String)
        case jobNotFound(String)
        case hostShuttingDown
        case hostOwnershipUnavailable
        case persistedRegistryUnavailable(String)
        case nestedBuildDenied

        public var code: String {
            switch self {
            case .invalidCommand,
                 .invalidWorkingDirectory,
                 .invalidConfiguration:
                "invalid_params"
            case .jobNotFound:
                "not_found"
            case .hostShuttingDown:
                "host_shutting_down"
            case .hostOwnershipUnavailable,
                 .persistedRegistryUnavailable:
                "queue_unavailable"
            case .nestedBuildDenied:
                "nested_build_denied"
            }
        }

        public var errorDescription: String? {
            switch self {
            case let .invalidCommand(msg),
                 let .invalidWorkingDirectory(msg),
                 let .invalidConfiguration(msg),
                 let .jobNotFound(msg):
                msg
            case .hostShuttingDown:
                "CtrlX is shutting down and is no longer accepting new Swift build jobs."
            case .hostOwnershipUnavailable:
                "CtrlX build queue does not hold exclusive ownership of this state directory."
            case let .persistedRegistryUnavailable(detail):
                "CtrlX build queue cannot start builds because persisted build process isolation could not be verified on startup: \(detail)"
            case .nestedBuildDenied:
                "Cannot submit a new Swift build job from inside a managed build process."
            }
        }
    }

    // MARK: - Command Planning & Sanitization (P2-1, P2-4)

    public struct SwiftBuildValidatedCommand: Sendable, Equatable {
        public let tool: SwiftBuildTool
        public let executablePath: String
        public let rawCommand: [String]
        public let toolArguments: [String]
        public let workingDirectory: String
        public let workspaceKey: String
        public let label: String
        public let sanitizedEnvironment: [String: String]
        public let requestedCompilerJobs: Int?
    }

    public struct SwiftBuildLaunchSpec: Sendable, Equatable {
        public let executablePath: String
        public let arguments: [String]
        public let workingDirectory: String
        public let environment: [String: String]
        public let effectiveCompilerJobs: Int?
        public let compilerJobsSource: SwiftBuildCompilerJobsSource
    }

    public enum SwiftBuildCommandPlanner {
        public typealias ExecutableResolver = @Sendable (_ rawExecutable: String) throws -> (tool: SwiftBuildTool, path: String)

        private static let disallowedXcodebuildFlags: Set<String> = [
            "-exportArchive",
            "-exportNotarizedApp",
            "-downloadPlatform",
            "-downloadComponent",
            "-runFirstLaunch",
            "-checkFirstLaunchStatus",
            "-importLocalizations",
            "-exportLocalizations",
        ]

        private static let blockedEnvironmentKeys: Set<String> = [
            "BASH_ENV",
            "ENV",
            "ZDOTDIR",
            "IFS",
            "PROMPT_COMMAND",
            "CTRLX_SOCKET",
            "CTRLX_BUILD_JOB_ID",
            "CTRLX_BUILD_COMPILER_JOBS",
        ]

        private static let blockedEnvironmentPrefixes: [String] = [
            "DYLD_",
            "LD_",
        ]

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

        public static func resolveDefaultExecutable(_ rawExecutable: String) throws -> (tool: SwiftBuildTool, path: String) {
            let trimmed = rawExecutable.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw SwiftBuildQueueError.invalidCommand("Build command executable cannot be empty.")
            }

            if !trimmed.contains("/") {
                switch trimmed {
                case "swift":
                    return (.swift, "/usr/bin/swift")
                case "xcodebuild":
                    return (.xcodebuild, "/usr/bin/xcodebuild")
                case "swiftc":
                    return (.swiftc, "/usr/bin/swiftc")
                default:
                    throw SwiftBuildQueueError.invalidCommand(
                        "Unsupported build tool '\(trimmed)'. Allowed tools: swift (build/test), xcodebuild, swiftc."
                    )
                }
            }

            guard trimmed.hasPrefix("/") else {
                throw SwiftBuildQueueError.invalidCommand(
                    "Relative executable paths are not allowed ('\(trimmed)'). Use swift, xcodebuild, swiftc, or an official Xcode/system path."
                )
            }

            let url = URL(fileURLWithPath: trimmed).standardizedFileURL
            guard !url.pathComponents.contains("..") else {
                throw SwiftBuildQueueError.invalidCommand("Executable path cannot contain '..'.")
            }

            let baseName = url.lastPathComponent
            let tool: SwiftBuildTool
            switch baseName {
            case "swift":
                tool = .swift
            case "xcodebuild":
                tool = .xcodebuild
            case "swiftc":
                tool = .swiftc
            default:
                throw SwiftBuildQueueError.invalidCommand(
                    "Unsupported build executable '\(baseName)'. Allowed tools: swift (build/test), xcodebuild, swiftc."
                )
            }

            let resolvedPath = url.resolvingSymlinksInPath().path
            let isTrustedLocation =
                url.path == "/usr/bin/\(baseName)"
                || resolvedPath == "/usr/bin/\(baseName)"
                || resolvedPath.hasPrefix("/Applications/Xcode")
                || resolvedPath.hasPrefix("/Library/Developer/")
            guard isTrustedLocation else {
                throw SwiftBuildQueueError.invalidCommand(
                    "Build executable '\(trimmed)' must be /usr/bin/\(baseName) or inside /Applications/Xcode*.app or /Library/Developer/."
                )
            }
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                throw SwiftBuildQueueError.invalidCommand("Build executable is not executable: \(url.path)")
            }
            return (tool, url.path)
        }

        public static func validate(
            command: [String],
            workingDirectory: String,
            workspaceKey explicitWorkspaceKey: String? = nil,
            label explicitLabel: String? = nil,
            environment callerEnvironment: [String: String] = [:],
            requestedCompilerJobs: Int? = nil,
            executableResolver: ExecutableResolver = resolveDefaultExecutable
        ) throws -> SwiftBuildValidatedCommand {
            guard let rawExecutable = command.first else {
                throw SwiftBuildQueueError.invalidCommand("A Swift or Xcode build command is required.")
            }
            let toolArguments = Array(command.dropFirst())
            let resolved = try executableResolver(rawExecutable)

            switch resolved.tool {
            case .swift:
                guard let subcommand = toolArguments.first, subcommand == "build" || subcommand == "test" else {
                    throw SwiftBuildQueueError.invalidCommand(
                        "Only 'swift build' and 'swift test' are allowed in the Swift build queue."
                    )
                }
            case .xcodebuild:
                for arg in toolArguments where disallowedXcodebuildFlags.contains(arg) {
                    throw SwiftBuildQueueError.invalidCommand(
                        "xcodebuild option '\(arg)' is not permitted in the Swift build queue."
                    )
                }
            case .swiftc:
                guard !toolArguments.isEmpty else {
                    throw SwiftBuildQueueError.invalidCommand("swiftc requires compiler arguments.")
                }
            }

            if let requestedCompilerJobs, requestedCompilerJobs < 1 {
                throw SwiftBuildQueueError.invalidConfiguration("compiler_jobs override must be >= 1.")
            }

            let canonicalCWD = try canonicalizeWorkingDirectory(workingDirectory)
            let workspaceKey = try resolveWorkspaceKey(
                workingDirectory: canonicalCWD,
                explicitKey: explicitWorkspaceKey
            )

            let defaultLabel: String = switch resolved.tool {
            case .swift:
                "swift \(toolArguments.first ?? "build") (\(URL(fileURLWithPath: workspaceKey).lastPathComponent))"
            case .xcodebuild:
                "xcodebuild (\(URL(fileURLWithPath: workspaceKey).lastPathComponent))"
            case .swiftc:
                "swiftc (\(URL(fileURLWithPath: workspaceKey).lastPathComponent))"
            }
            let trimmedLabel = explicitLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedLabel = (trimmedLabel?.isEmpty == false ? trimmedLabel! : defaultLabel)

            let sanitizedEnv = sanitizeEnvironment(callerEnvironment)

            return SwiftBuildValidatedCommand(
                tool: resolved.tool,
                executablePath: resolved.path,
                rawCommand: command,
                toolArguments: toolArguments,
                workingDirectory: canonicalCWD,
                workspaceKey: workspaceKey,
                label: resolvedLabel,
                sanitizedEnvironment: sanitizedEnv,
                requestedCompilerJobs: requestedCompilerJobs
            )
        }

        public static func canonicalizeWorkingDirectory(_ path: String) throws -> String {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("/") else {
                throw SwiftBuildQueueError.invalidWorkingDirectory("Working directory must be an absolute path: '\(path)'.")
            }
            var isDir: ObjCBool = false
            let resolved = URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path
            guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue else {
                throw SwiftBuildQueueError.invalidWorkingDirectory("Working directory does not exist or is not a directory: '\(path)'.")
            }
            return resolved
        }

        /// Resolves workspace serialization key for a canonicalized directory.
        /// Walks upward looking for a `.git` directory (primary checkout) OR `.git`
        /// file (Git linked worktree) so each worktree gets its own distinct key
        /// while subdirectories inside the same worktree serialize together.
        public static func resolveWorkspaceKey(
            workingDirectory canonicalCWD: String,
            explicitKey: String? = nil
        ) throws -> String {
            if let explicitKey {
                let trimmed = explicitKey.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw SwiftBuildQueueError.invalidConfiguration("workspace_key cannot be empty.")
                }
                if trimmed.hasPrefix("/") {
                    let standardized = URL(fileURLWithPath: trimmed).standardizedFileURL
                    if FileManager.default.fileExists(atPath: standardized.path) {
                        return standardized.resolvingSymlinksInPath().path
                    }
                    return standardized.path
                }
                return trimmed
            }

            let fm = FileManager.default
            var current = URL(fileURLWithPath: canonicalCWD, isDirectory: true)
            while true {
                let gitMarker = current.appendingPathComponent(".git").path
                if fm.fileExists(atPath: gitMarker) {
                    return current.path
                }
                let parent = current.deletingLastPathComponent()
                if parent.path == current.path {
                    break
                }
                current = parent
            }
            return canonicalCWD
        }

        public static func sanitizeEnvironment(_ callerEnvironment: [String: String]) -> [String: String] {
            var base: [String: String] = [:]
            let hostEnv = ProcessInfo.processInfo.environment
            for safeHostKey in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE"] {
                if let value = hostEnv[safeHostKey], !value.isEmpty {
                    base[safeHostKey] = value
                }
            }
            base["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

            for (key, value) in callerEnvironment {
                guard !key.isEmpty, !key.contains("="), !key.contains("\0"), !value.contains("\0") else { continue }
                if blockedEnvironmentKeys.contains(key) { continue }
                if blockedEnvironmentPrefixes.contains(where: { key.hasPrefix($0) }) { continue }
                base[key] = value
            }
            return base
        }

        private static let swiftValueFlags: Set<String> = [
            "-Xswiftc", "-Xcc", "-Xcxx", "-Xlinker", "-Xmanifest", "-Xbuild-tools-swiftc",
            "--package-path", "--scratch-path", "--build-path", "--cache-path",
            "--config-path", "--security-path", "--manifest-cache",
            "--configuration", "-c", "--product", "--target", "--filter", "--skip",
            "--triple", "--sdk", "--swift-sdk", "--destination", "--toolchain",
            "--xunit-output", "--num-workers",
        ]

        private static let swiftcValueFlags: Set<String> = [
            "-Xfrontend", "-Xcc", "-Xllvm", "-Xlinker", "-Xclang-linker", "-Xdriver",
            "-o", "-I", "-L", "-F", "-sdk", "-target", "-module-name", "-emit-module-path",
        ]

        private static let xcodebuildValueFlags: Set<String> = [
            "-project", "-workspace", "-scheme", "-target", "-configuration",
            "-destination", "-derivedDataPath", "-resultBundlePath", "-xcconfig",
            "-archivePath", "-sdk", "-toolchain", "-clonedSourcePackagesDirPath",
        ]

        public static func hasExplicitParallelismArgument(tool: SwiftBuildTool, arguments: [String]) -> Bool {
            let endIndex = (tool == .swift ? arguments.firstIndex(of: "--") : nil) ?? arguments.count

            switch tool {
            case .swift:
                // Index 0 is the verified SwiftPM subcommand (`build` / `test`).
                var index = min(1, endIndex)
                while index < endIndex {
                    let arg = arguments[index]
                    if swiftValueFlags.contains(arg) {
                        index += 2
                        continue
                    }
                    if arg == "-j" || arg == "--jobs" || arg.hasPrefix("--jobs=") {
                        return true
                    }
                    if arg.hasPrefix("-j"), arg.count > 2, arg.dropFirst(2).allSatisfy(\.isNumber) {
                        return true
                    }
                    index += 1
                }
                return false
            case .xcodebuild:
                var index = 0
                while index < endIndex {
                    let arg = arguments[index]
                    if xcodebuildValueFlags.contains(arg) {
                        index += 2
                        continue
                    }
                    if arg == "-jobs" || arg.hasPrefix("-jobs=") {
                        return true
                    }
                    if arg.hasPrefix("IDEBuildOperationMaxNumberOfConcurrentCompileTasks=") {
                        return true
                    }
                    index += 1
                }
                return false
            case .swiftc:
                var index = 0
                while index < endIndex {
                    let arg = arguments[index]
                    if swiftcValueFlags.contains(arg) {
                        index += 2
                        continue
                    }
                    if arg == "-j" {
                        return true
                    }
                    if arg.hasPrefix("-j"), arg.count > 2, arg.dropFirst(2).allSatisfy(\.isNumber) {
                        return true
                    }
                    index += 1
                }
                return false
            }
        }

        public static func finalizeForLaunch(
            validated: SwiftBuildValidatedCommand,
            jobID: UUID,
            configuration: SwiftBuildQueueConfiguration
        ) -> SwiftBuildLaunchSpec {
            var finalArgs = validated.toolArguments
            var env = validated.sanitizedEnvironment
            env["CTRLX_BUILD_JOB_ID"] = jobID.uuidString

            if hasExplicitParallelismArgument(tool: validated.tool, arguments: validated.toolArguments) {
                return SwiftBuildLaunchSpec(
                    executablePath: validated.executablePath,
                    arguments: finalArgs,
                    workingDirectory: validated.workingDirectory,
                    environment: env,
                    effectiveCompilerJobs: nil,
                    compilerJobsSource: .explicitArgument
                )
            }

            let computed = effectiveCompilerJobs(
                hostCores: configuration.hostProcessorCount,
                maxConcurrentJobs: configuration.maxConcurrentJobs,
                configuredCompilerJobs: configuration.configuredCompilerJobs,
                jobOverride: validated.requestedCompilerJobs
            )
            env["CTRLX_BUILD_COMPILER_JOBS"] = String(computed.value)

            switch validated.tool {
            case .swift:
                // Insert immediately after `build` / `test` and before any `--`.
                finalArgs.insert(contentsOf: ["-j", String(computed.value)], at: 1)
            case .xcodebuild:
                finalArgs.insert(contentsOf: ["-jobs", String(computed.value)], at: 0)
            case .swiftc:
                finalArgs.insert(contentsOf: ["-j", String(computed.value)], at: 0)
            }

            return SwiftBuildLaunchSpec(
                executablePath: validated.executablePath,
                arguments: finalArgs,
                workingDirectory: validated.workingDirectory,
                environment: env,
                effectiveCompilerJobs: computed.value,
                compilerJobsSource: computed.source
            )
        }
    }

    // MARK: - Process Runner (POSIX Process Group)

    public struct SwiftBuildRunningProcessHandle: Sendable {
        public let processID: Int32
        public let runtimeID: String
        public let terminate: @Sendable (_ graceSeconds: TimeInterval) -> Void
        public let waitForExit: @Sendable () async -> Int32

        public init(
            processID: Int32,
            runtimeID: String,
            terminate: @escaping @Sendable (_ graceSeconds: TimeInterval) -> Void,
            waitForExit: @escaping @Sendable () async -> Int32
        ) {
            self.processID = processID
            self.runtimeID = runtimeID
            self.terminate = terminate
            self.waitForExit = waitForExit
        }
    }

    public struct SwiftBuildProcessRunner: Sendable {
        public var spawn: @Sendable (
            _ spec: SwiftBuildLaunchSpec,
            _ onOutput: @escaping @Sendable (Data) -> Void
        ) throws -> SwiftBuildRunningProcessHandle

        public init(
            spawn: @escaping @Sendable (
                _ spec: SwiftBuildLaunchSpec,
                _ onOutput: @escaping @Sendable (Data) -> Void
            ) throws -> SwiftBuildRunningProcessHandle
        ) {
            self.spawn = spawn
        }

        public static let live = SwiftBuildProcessRunner { spec, onOutput in
            try POSIXSwiftBuildProcess.spawn(spec: spec, onOutput: onOutput)
        }
    }

    private enum POSIXSwiftBuildProcess {
        static func isProcessGroupAlive(_ pgid: Int32) -> Bool {
            guard pgid > 0 else { return false }
            if Darwin.kill(-pgid, 0) == 0 {
                return true
            }
            return errno == EPERM
        }

        private final class ExitWaitBox: @unchecked Sendable {
            private let condition = NSCondition()
            private var exitCode: Int32?
            private var exitedAt: ContinuousClock.Instant?

            func markExited(_ code: Int32) {
                condition.lock()
                if exitCode == nil {
                    exitCode = code
                    exitedAt = .now
                }
                condition.broadcast()
                condition.unlock()
            }

            func snapshot() -> (code: Int32, at: ContinuousClock.Instant)? {
                condition.lock()
                defer { condition.unlock() }
                guard let code = exitCode, let at = exitedAt else { return nil }
                return (code, at)
            }

            func waitForExitCode() -> Int32 {
                condition.lock()
                defer { condition.unlock() }
                while exitCode == nil {
                    condition.wait()
                }
                return exitCode ?? 1
            }
        }

        private final class LifecycleState: @unchecked Sendable {
            private struct Inner {
                var finished = false
                var exitCode: Int32?
                var cancelRequested = false
                var killEscalationScheduled = false
                var waiters: [CheckedContinuation<Int32, Never>] = []
            }

            private let lock = OSAllocatedUnfairLock(initialState: Inner())
            let pid: Int32

            init(pid: Int32) {
                self.pid = pid
            }

            func finish(exitCode: Int32) {
                let (wasCancelled, waiters) = lock.withLock { state -> (Bool, [CheckedContinuation<Int32, Never>]) in
                    guard !state.finished else { return (state.cancelRequested, []) }
                    state.finished = true
                    state.exitCode = exitCode
                    let pending = state.waiters
                    state.waiters.removeAll()
                    return (state.cancelRequested, pending)
                }
                if wasCancelled, pid > 0 {
                    // Best-effort mop-up for any surviving process group descendants.
                    _ = Darwin.kill(-pid, SIGKILL)
                }
                for waiter in waiters {
                    waiter.resume(returning: exitCode)
                }
            }

            func waitForExit() async -> Int32 {
                await withCheckedContinuation { continuation in
                    let immediate: Int32? = lock.withLock { state in
                        if let code = state.exitCode {
                            return code
                        }
                        state.waiters.append(continuation)
                        return nil
                    }
                    if let immediate {
                        continuation.resume(returning: immediate)
                    }
                }
            }

            func terminate(graceSeconds: TimeInterval) {
                let shouldScheduleEscalation = lock.withLock { state -> Bool in
                    state.cancelRequested = true
                    guard !state.finished else { return false }
                    if state.killEscalationScheduled {
                        return false
                    }
                    state.killEscalationScheduled = true
                    return true
                }
                guard pid > 0 else { return }
                // Child is its own process group leader (`POSIX_SPAWN_SETPGROUP` + pgroup 0).
                _ = Darwin.kill(-pid, SIGTERM)
                guard shouldScheduleEscalation else { return }

                let delay = max(0.05, graceSeconds)
                Task.detached(priority: .utility) { [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard let self else { return }
                    let stillRunning = self.lock.withLock { !$0.finished }
                    if stillRunning || Darwin.kill(-self.pid, 0) == 0 {
                        _ = Darwin.kill(-self.pid, SIGKILL)
                    }
                }
            }
        }

        static func spawn(
            spec: SwiftBuildLaunchSpec,
            onOutput: @escaping @Sendable (Data) -> Void
        ) throws -> SwiftBuildRunningProcessHandle {
            var pipeFDs: [Int32] = [-1, -1]
            guard Darwin.pipe(&pipeFDs) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                    NSLocalizedDescriptionKey: "pipe() failed while starting build process.",
                ])
            }
            let readFD = pipeFDs[0]
            let writeFD = pipeFDs[1]
            _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)
            _ = fcntl(writeFD, F_SETFD, FD_CLOEXEC)

            var fileActions: posix_spawn_file_actions_t?
            guard posix_spawn_file_actions_init(&fileActions) == 0 else {
                Darwin.close(readFD)
                Darwin.close(writeFD)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                    NSLocalizedDescriptionKey: "posix_spawn_file_actions_init failed.",
                ])
            }
            defer { posix_spawn_file_actions_destroy(&fileActions) }

            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&fileActions, writeFD, STDOUT_FILENO)
            posix_spawn_file_actions_adddup2(&fileActions, writeFD, STDERR_FILENO)
            posix_spawn_file_actions_addchdir_np(&fileActions, spec.workingDirectory)

            var attr: posix_spawnattr_t?
            guard posix_spawnattr_init(&attr) == 0 else {
                Darwin.close(readFD)
                Darwin.close(writeFD)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                    NSLocalizedDescriptionKey: "posix_spawnattr_init failed.",
                ])
            }
            defer { posix_spawnattr_destroy(&attr) }

            var defaultSignals = sigset_t()
            sigemptyset(&defaultSignals)
            sigaddset(&defaultSignals, SIGINT)
            sigaddset(&defaultSignals, SIGTERM)
            sigaddset(&defaultSignals, SIGHUP)
            sigaddset(&defaultSignals, SIGPIPE)
            posix_spawnattr_setsigdefault(&attr, &defaultSignals)

            var emptyMask = sigset_t()
            sigemptyset(&emptyMask)
            posix_spawnattr_setsigmask(&attr, &emptyMask)

            // `pgroup = 0` atomically makes the spawned child its own process group leader
            // before `execve`, and `POSIX_SPAWN_CLOEXEC_DEFAULT` prevents inheriting Host FDs.
            posix_spawnattr_setpgroup(&attr, 0)
            let flags = Int16(truncatingIfNeeded:
                POSIX_SPAWN_SETPGROUP
                    | POSIX_SPAWN_CLOEXEC_DEFAULT
                    | POSIX_SPAWN_SETSIGDEF
                    | POSIX_SPAWN_SETSIGMASK)
            posix_spawnattr_setflags(&attr, flags)

            let fullArgv = [spec.executablePath] + spec.arguments
            var cArgv: [UnsafeMutablePointer<CChar>?] = fullArgv.map { strdup($0) }
            cArgv.append(nil)
            defer {
                for ptr in cArgv where ptr != nil {
                    free(ptr)
                }
            }

            let envEntries = spec.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            var cEnvp: [UnsafeMutablePointer<CChar>?] = envEntries.map { strdup($0) }
            cEnvp.append(nil)
            defer {
                for ptr in cEnvp where ptr != nil {
                    free(ptr)
                }
            }

            var childPID: pid_t = 0
            let rc = spec.executablePath.withCString { execCStr in
                cArgv.withUnsafeMutableBufferPointer { argvBuf in
                    cEnvp.withUnsafeMutableBufferPointer { envpBuf in
                        posix_spawn(&childPID, execCStr, &fileActions, &attr, argvBuf.baseAddress, envpBuf.baseAddress)
                    }
                }
            }
            // Parent must close the write end immediately so EOF fires when child exits.
            Darwin.close(writeFD)

            guard rc == 0, childPID > 0 else {
                Darwin.close(readFD)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(rc), userInfo: [
                    NSLocalizedDescriptionKey: "Failed to spawn '\(spec.executablePath)': \(String(cString: strerror(rc)))",
                ])
            }

            let spawnedPID = childPID
            let runtimeID = PluginIngressPeerClient.liveValue.captureProcess(spawnedPID)?.processes.first?.runtimeID ?? ""
            let lifecycle = LifecycleState(pid: spawnedPID)
            let exitBox = ExitWaitBox()

            // Reap the build root independently so inherited stdout/stderr pipes in
            // background children cannot hold the build slot open indefinitely (P2-3).
            Thread.detachNewThread {
                var status: Int32 = 0
                while true {
                    let reaped = Darwin.waitpid(spawnedPID, &status, 0)
                    if reaped < 0, errno == EINTR {
                        continue
                    }
                    break
                }
                let exitCode: Int32
                if (status & 0x7F) == 0 {
                    exitCode = (status >> 8) & 0xFF
                } else {
                    exitCode = 128 + (status & 0x7F)
                }
                exitBox.markExited(exitCode)
            }

            // Dedicated non-blocking pipe drainer delivers remaining output up to a bounded
            // tail window after the root process exits, preserving output-before-completion ordering.
            Thread.detachNewThread {
                let currentFlags = fcntl(readFD, F_GETFL)
                if currentFlags >= 0 {
                    _ = fcntl(readFD, F_SETFL, currentFlags | O_NONBLOCK)
                }
                var buffer = [UInt8](repeating: 0, count: 16_384)
                var lastDataAt = ContinuousClock.now
                var finishedReading = false

                while !finishedReading {
                    var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                    let pollRC = Darwin.poll(&pfd, 1, 20)
                    if pollRC < 0 {
                        if errno == EINTR {
                            continue
                        }
                        break
                    }
                    if pollRC > 0, (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                        while true {
                            let n = Darwin.read(readFD, &buffer, buffer.count)
                            if n > 0 {
                                lastDataAt = .now
                                onOutput(Data(buffer[0..<n]))
                                if
                                    let (_, exitedAt) = exitBox.snapshot(),
                                    exitedAt.duration(to: .now) >= .milliseconds(250) {
                                    finishedReading = true
                                    break
                                }
                            } else if n == 0 {
                                finishedReading = true
                                break
                            } else if errno == EINTR {
                                continue
                            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                                break
                            } else {
                                finishedReading = true
                                break
                            }
                        }
                    }
                    if !finishedReading, let (_, exitedAt) = exitBox.snapshot() {
                        let now = ContinuousClock.now
                        let sinceExit = exitedAt.duration(to: now)
                        let sinceData = lastDataAt.duration(to: now)
                        if sinceExit >= .milliseconds(250) || (sinceExit >= .milliseconds(80) && sinceData >= .milliseconds(80)) {
                            break
                        }
                    }
                }
                Darwin.close(readFD)

                let finalExitCode = exitBox.waitForExitCode()
                lifecycle.finish(exitCode: finalExitCode)
            }

            return SwiftBuildRunningProcessHandle(
                processID: spawnedPID,
                runtimeID: runtimeID,
                terminate: { grace in lifecycle.terminate(graceSeconds: grace) },
                waitForExit: { await lifecycle.waitForExit() }
            )
        }
    }

    // MARK: - Decoupled Log & Stream Events (P2-3)

    public enum SwiftBuildStreamEvent: Sendable {
        case stateChanged(SwiftBuildJobRecord)
        case logChunk(lines: [String], offset: Int, truncated: Bool)
        case completed(SwiftBuildJobRecord)
    }

    public struct SwiftBuildSubscription: Sendable {
        public let job: SwiftBuildJobRecord
        public let initialLines: [String]
        public let initialOffset: Int
        public let stream: AsyncStream<SwiftBuildStreamEvent>?
        public let didLag: @Sendable () -> Bool
        public let unsubscribe: @Sendable () async -> Void
    }

    private final class BoundedJobLogWriter: @unchecked Sendable {
        struct OutputUpdate {
            let lines: [String]
            let deliveredBytes: Int
            let persistedBytes: Int
            let truncated: Bool
            let storageError: String?
        }

        private struct State {
            var fileHandle: FileHandle?
            var acceptedBytes: Int = 0
            var persistedBytes: Int = 0
            var deliveredBytes: Int = 0
            var truncated: Bool = false
            var storageError: String?
            var lineRemainder = Data()
            var closed = false
        }

        let fileURL: URL
        let maxBytes: Int
        private let lock = OSAllocatedUnfairLock(initialState: State())

        init(fileURL: URL, maxBytes: Int) {
            self.fileURL = fileURL
            self.maxBytes = max(128, maxBytes)
            let dir = fileURL.deletingLastPathComponent()
            var openedHandle: FileHandle?
            var openError: String?
            do {
                try FileManager.default.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                if !FileManager.default.createFile(
                    atPath: fileURL.path,
                    contents: nil,
                    attributes: [.posixPermissions: 0o600]
                ) {
                    openError = "Failed to create build log file at \(fileURL.path)."
                } else {
                    openedHandle = try FileHandle(forWritingTo: fileURL)
                }
            } catch {
                openError = error.localizedDescription
            }
            let finalHandle = openedHandle
            let finalError = openError
            lock.withLock {
                $0.fileHandle = finalHandle
                $0.storageError = finalError
            }
        }

        /// Writes up to `maxBytes` to disk while always draining incoming chunks so
        /// the child process never blocks on a full pipe. Tracks `deliveredBytes`
        /// (monotonic emitted-line cursor) separately from `persistedBytes` (actual bytes
        /// written to disk).
        func append(_ data: Data) -> OutputUpdate {
            lock.withLock { state in
                guard !state.closed, !data.isEmpty else {
                    return OutputUpdate(
                        lines: [],
                        deliveredBytes: state.deliveredBytes,
                        persistedBytes: state.persistedBytes,
                        truncated: state.truncated,
                        storageError: state.storageError
                    )
                }
                if state.truncated {
                    return OutputUpdate(
                        lines: [],
                        deliveredBytes: state.deliveredBytes,
                        persistedBytes: state.persistedBytes,
                        truncated: true,
                        storageError: state.storageError
                    )
                }

                let remaining = max(0, maxBytes - state.acceptedBytes)
                var toPersist: Data
                var newlyTruncated = false
                if data.count <= remaining {
                    toPersist = data
                } else {
                    toPersist = data.prefix(remaining)
                    let notice = "\n[ctrlx-build-queue: log truncated at \(maxBytes) bytes]\n"
                    toPersist.append(Data(notice.utf8))
                    state.truncated = true
                    newlyTruncated = true
                }

                if let handle = state.fileHandle, !toPersist.isEmpty {
                    do {
                        try handle.write(contentsOf: toPersist)
                        state.persistedBytes += toPersist.count
                    } catch {
                        if state.storageError == nil {
                            state.storageError = error.localizedDescription
                        }
                        try? handle.close()
                        state.fileHandle = nil
                    }
                }
                state.acceptedBytes += toPersist.count

                state.lineRemainder.append(toPersist)
                var lines: [String] = []
                while let nl = state.lineRemainder.firstIndex(of: 10) {
                    let lineData = Data(state.lineRemainder.prefix(upTo: nl))
                    let consumedCount = state.lineRemainder.distance(from: state.lineRemainder.startIndex, to: nl) + 1
                    state.lineRemainder.removeSubrange(...nl)
                    lines.append(Self.decodeUTF8(lineData))
                    state.deliveredBytes += consumedCount
                }
                if newlyTruncated, !state.lineRemainder.isEmpty {
                    let flushedCount = state.lineRemainder.count
                    lines.append(Self.decodeUTF8(state.lineRemainder))
                    state.lineRemainder.removeAll(keepingCapacity: false)
                    state.deliveredBytes += flushedCount
                }
                return OutputUpdate(
                    lines: lines,
                    deliveredBytes: state.deliveredBytes,
                    persistedBytes: state.persistedBytes,
                    truncated: state.truncated,
                    storageError: state.storageError
                )
            }
        }

        func finish() -> OutputUpdate {
            lock.withLock { state in
                guard !state.closed else {
                    return OutputUpdate(
                        lines: [],
                        deliveredBytes: state.deliveredBytes,
                        persistedBytes: state.persistedBytes,
                        truncated: state.truncated,
                        storageError: state.storageError
                    )
                }
                state.closed = true
                var trailing: [String] = []
                if !state.lineRemainder.isEmpty {
                    let flushedCount = state.lineRemainder.count
                    trailing.append(Self.decodeUTF8(state.lineRemainder))
                    state.lineRemainder.removeAll(keepingCapacity: false)
                    state.deliveredBytes += flushedCount
                }
                if let handle = state.fileHandle {
                    do {
                        try handle.close()
                    } catch {
                        if state.storageError == nil {
                            state.storageError = error.localizedDescription
                        }
                    }
                    state.fileHandle = nil
                }
                return OutputUpdate(
                    lines: trailing,
                    deliveredBytes: state.deliveredBytes,
                    persistedBytes: state.persistedBytes,
                    truncated: state.truncated,
                    storageError: state.storageError
                )
            }
        }

        static func decodeUTF8(_ data: Data) -> String {
            if let valid = String(bytes: data, encoding: .utf8) {
                return valid
            }
            // Lossy UTF-8 replacement fallback for arbitrary compiler byte streams.
            // swiftlint:disable:next optional_data_string_conversion
            return String(decoding: data, as: UTF8.self)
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

        public init(configuration: SwiftBuildQueueConfiguration = SwiftBuildQueueConfiguration(maxConcurrentJobs: 1, configuredCompilerJobs: 0)) {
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

    // MARK: - Host Build Queue Actor (P1-1, P2-1, P2-2, P2-3, P2-4)

    public actor SwiftBuildQueueService {
        public static let defaultMaxLogBytesPerJob = 16 * 1_024 * 1_024
        public static let defaultMaxRetainedCompletedJobs = 100
        public static let defaultCancelGraceSeconds: TimeInterval = 2.5

        private struct MutableJob {
            let id: UUID
            let sequence: UInt64
            let validated: SwiftBuildValidatedCommand
            let owner: SwiftBuildJobOwner
            let submittedAt: Date
            let logURL: URL
            var effectiveCommand: [String]?
            var effectiveCompilerJobs: Int?
            var compilerJobsSource: SwiftBuildCompilerJobsSource?
            var state: SwiftBuildJobState = .queued
            var startedAt: Date?
            var finishedAt: Date?
            var exitCode: Int32?
            var processID: Int32?
            var logBytes: Int = 0
            var logTruncated: Bool = false
            var logError: String?
            var errorMessage: String?
            var cancellationReason: String?
            var cancelRequested: Bool = false

            func record() -> SwiftBuildJobRecord {
                SwiftBuildJobRecord(
                    id: id,
                    sequence: sequence,
                    label: validated.label,
                    tool: validated.tool,
                    command: validated.rawCommand,
                    effectiveCommand: effectiveCommand,
                    workingDirectory: validated.workingDirectory,
                    workspaceKey: validated.workspaceKey,
                    owner: owner,
                    requestedCompilerJobs: validated.requestedCompilerJobs,
                    effectiveCompilerJobs: effectiveCompilerJobs,
                    compilerJobsSource: compilerJobsSource,
                    state: state,
                    submittedAt: submittedAt,
                    startedAt: startedAt,
                    finishedAt: finishedAt,
                    exitCode: exitCode,
                    processID: processID,
                    logPath: logURL.path,
                    logBytes: logBytes,
                    logTruncated: logTruncated,
                    logError: logError,
                    errorMessage: errorMessage,
                    cancellationReason: cancellationReason
                )
            }
        }

        private struct SubscriberEntry {
            let id: UUID
            let includeLogs: Bool
            let minLogOffset: Int
            let continuation: AsyncStream<SwiftBuildStreamEvent>.Continuation
            let lagged: OSAllocatedUnfairLock<Bool>
        }

        private struct PersistedBuildProcessGroup: Codable, Sendable, Equatable {
            let processID: Int32
            let runtimeID: String
            let bootTimeSeconds: Int64
        }

        /// Advisory non-blocking `flock` holder guarding `<stateRoot>/build-queue/.owner.lock`.
        /// On macOS/BSD, `flock` locks per open file description, preventing both concurrent
        /// processes and concurrent in-process instances from pruning another owner's active
        /// logs or overwriting its persisted PGID registry (P1-1, P2-6).
        private final class HostOwnerLock: @unchecked Sendable {
            private let lock = OSAllocatedUnfairLock<Int32>(initialState: -1)

            var isHeld: Bool {
                lock.withLock { $0 >= 0 }
            }

            func tryAcquire(at url: URL) -> Bool {
                lock.withLock { fd in
                    if fd >= 0 { return true }
                    let dir = url.deletingLastPathComponent()
                    try? FileManager.default.createDirectory(
                        at: dir,
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                    // macOS/BSD `O_EXLOCK | O_NONBLOCK` atomically acquires a per-FD exclusive
                    // advisory lock equivalent to `flock(LOCK_EX | LOCK_NB)`, avoiding the
                    // Swift `Darwin.flock` struct-vs-function name collision and closing cleanly
                    // on `Darwin.close(fd)` (or kernel teardown on crash).
                    let opened = Darwin.open(
                        url.path,
                        O_CREAT | O_RDWR | O_CLOEXEC | O_EXLOCK | O_NONBLOCK,
                        0o600
                    )
                    guard opened >= 0 else { return false }
                    fd = opened
                    return true
                }
            }

            func release() {
                let fdToClose: Int32 = lock.withLock { fd in
                    let current = fd
                    fd = -1
                    return current
                }
                if fdToClose >= 0 {
                    Darwin.close(fdToClose)
                }
            }

            deinit {
                release()
            }
        }

        private struct LiveLogStats {
            var deliveredBytes: Int = 0
            var persistedBytes: Int = 0
            var truncated: Bool = false
            var storageError: String?
        }

        private struct SyncGuardState {
            var runningCount: Int = 0
            var queuedCount: Int = 0
            var isAdmissionClosed: Bool = false
            var activeBuildProcesses: [UUID: ManagedAgentProcessSnapshot.AgentProcess] = [:]
            /// Exited build process groups retained until the kernel confirms zero members
            /// remain (`ESRCH`), preventing surviving background children from regaining
            /// CtrlX operator privileges after the build root exits or Host restarts (P1-1).
            var retainedExitedBuildProcesses: [Int32: ManagedAgentProcessSnapshot.AgentProcess] = [:]
            /// Non-nil when startup recovery of `active-pgids.json` encountered a read,
            /// file-type, or JSON decoding failure (distinct from normal `ENOENT`). Causes
            /// operator CLI authorization and new build admission to fail closed (P1-1).
            var persistedPGIDRecoveryError: String?
            var subscribers: [UUID: [UUID: SubscriberEntry]] = [:]
            var liveLogStats: [UUID: LiveLogStats] = [:]
        }

        private let queueRootDirectory: URL
        private let logsDirectory: URL
        private let ownerLockURL: URL
        private let persistedPGIDsURL: URL
        private let ownerLock = HostOwnerLock()
        private let processRunner: SwiftBuildProcessRunner
        private let executableResolver: SwiftBuildCommandPlanner.ExecutableResolver
        private let isProcessGroupAlive: @Sendable (Int32) -> Bool
        private let signalProcessGroup: @Sendable (Int32, Int32) -> Void
        private let inspectProcess: @Sendable (Int32) -> PluginIngressPeer?
        private let bootTimeProvider: @Sendable () -> Int64
        private let maxLogBytesPerJob: Int
        private let maxRetainedCompletedJobs: Int
        private let cancelGraceSeconds: TimeInterval
        private let onSnapshotChanged: (@MainActor @Sendable (SwiftBuildQueueSnapshot) -> Void)?
        private let logger = Logger(label: "com.jicezeng.ctrlx.buildqueue")

        /// Synchronously readable without hopping onto the actor so `AppShutdownDelegate`
        /// (atomic installer quit admission lock), `CLICallerAuthorizer` (active & surviving
        /// build PID/PGID snapshot), and POSIX pipe log delivery preserve strict happens-before
        /// ordering with zero races.
        private let syncGuard = OSAllocatedUnfairLock(initialState: SyncGuardState())
        /// Serializes fresh snapshot capture + atomic disk writes/unlinks of `active-pgids.json`
        /// so concurrent callers (auth pruning vs new build spawn) can never overwrite or delete
        /// a newer PGID set with a stale snapshot. Lock order is strictly `persistPGIDLock -> syncGuard` (P1-1).
        private let persistPGIDLock = OSAllocatedUnfairLock()

        private var configuration: SwiftBuildQueueConfiguration
        private var nextSequence: UInt64 = 0
        private var jobs: [UUID: MutableJob] = [:]
        private var queuedOrder: [UUID] = []
        private var runningJobIDs: Set<UUID> = []
        private var activeWorkspaces: Set<String> = []
        private var completedOrder: [UUID] = []
        private var activeHandles: [UUID: SwiftBuildRunningProcessHandle] = [:]
        private var activeTasks: [UUID: Task<Void, Never>] = [:]
        private var hasExecutedShutdown = false

        public static func defaultIsProcessGroupAlive(_ pgid: Int32) -> Bool {
            POSIXSwiftBuildProcess.isProcessGroupAlive(pgid)
        }

        public static func defaultSignalProcessGroup(_ pgid: Int32, signal: Int32) {
            guard pgid > 0 else { return }
            _ = Darwin.kill(-pgid, signal)
        }

        public static func defaultInspectProcess(_ pid: Int32) -> PluginIngressPeer? {
            PluginIngressPeerClient.liveValue.captureProcess(pid)
        }

        public static func currentSystemBootTimeSeconds() -> Int64 {
            var tv = timeval()
            var size = MemoryLayout<timeval>.size
            var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
            guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return 0 }
            return Int64(tv.tv_sec)
        }

        public static func jobLogFileName(for jobID: UUID) -> String {
            "build-job-\(jobID.uuidString).log"
        }

        public static func isManagedJobLogFileName(_ name: String) -> Bool {
            guard name.hasPrefix("build-job-"), name.hasSuffix(".log") else { return false }
            let start = name.index(name.startIndex, offsetBy: "build-job-".count)
            let end = name.index(name.endIndex, offsetBy: -".log".count)
            guard start < end else { return false }
            return UUID(uuidString: String(name[start..<end])) != nil
        }

        public init(
            stateRoot: URL,
            maxConcurrentJobs: Int = 1,
            configuredCompilerJobs: Int = 0,
            hostProcessorCount: Int = SwiftBuildCommandPlanner.defaultHostProcessorCount(),
            maxLogBytesPerJob: Int = defaultMaxLogBytesPerJob,
            maxRetainedCompletedJobs: Int = defaultMaxRetainedCompletedJobs,
            cancelGraceSeconds: TimeInterval = defaultCancelGraceSeconds,
            autoActivateOwnership: Bool = true,
            processRunner: SwiftBuildProcessRunner = .live,
            executableResolver: @escaping SwiftBuildCommandPlanner.ExecutableResolver = SwiftBuildCommandPlanner.resolveDefaultExecutable,
            isProcessGroupAlive: @escaping @Sendable (Int32) -> Bool = SwiftBuildQueueService.defaultIsProcessGroupAlive,
            signalProcessGroup: @escaping @Sendable (Int32, Int32) -> Void = SwiftBuildQueueService.defaultSignalProcessGroup,
            inspectProcess: @escaping @Sendable (Int32) -> PluginIngressPeer? = SwiftBuildQueueService.defaultInspectProcess,
            bootTimeProvider: @escaping @Sendable () -> Int64 = SwiftBuildQueueService.currentSystemBootTimeSeconds,
            onSnapshotChanged: (@MainActor @Sendable (SwiftBuildQueueSnapshot) -> Void)? = nil
        ) {
            let queueRoot = stateRoot.appendingPathComponent("build-queue", isDirectory: true)
            self.queueRootDirectory = queueRoot
            self.logsDirectory = queueRoot.appendingPathComponent("logs", isDirectory: true)
            self.ownerLockURL = queueRoot.appendingPathComponent(".owner.lock")
            self.persistedPGIDsURL = queueRoot.appendingPathComponent("active-pgids.json")
            self.configuration = SwiftBuildQueueConfiguration(
                maxConcurrentJobs: maxConcurrentJobs,
                configuredCompilerJobs: configuredCompilerJobs,
                hostProcessorCount: hostProcessorCount
            )
            self.maxLogBytesPerJob = max(128, maxLogBytesPerJob)
            self.maxRetainedCompletedJobs = max(1, maxRetainedCompletedJobs)
            self.cancelGraceSeconds = max(0.05, cancelGraceSeconds)
            self.processRunner = processRunner
            self.executableResolver = executableResolver
            self.isProcessGroupAlive = isProcessGroupAlive
            self.signalProcessGroup = signalProcessGroup
            self.inspectProcess = inspectProcess
            self.bootTimeProvider = bootTimeProvider
            self.onSnapshotChanged = onSnapshotChanged
            if autoActivateOwnership {
                activateOwnershipSync()
            }
        }

        /// Claims exclusive Host ownership over `<stateRoot>/build-queue/`, reloads any
        /// verified surviving managed build PGIDs after a prior crash/restart (P1-1), and
        /// enforces bounded retention on orphaned managed log files (P2-6). Passive instances
        /// (such as unit-test `AppCoordinator()` without an active API socket) never call this
        /// and therefore never mutate or prune a live Host's queue directory.
        public func activateAsHostOwner() {
            activateOwnershipSync()
        }

        public func releaseHostOwnership() {
            ownerLock.release()
        }

        private nonisolated func activateOwnershipSync() {
            // Only the exclusive lock owner may reload/adopt persisted PGIDs or prune disk logs (P1-2, P2-6).
            guard ownerLock.tryAcquire(at: ownerLockURL) else {
                syncGuard.withLock {
                    $0.persistedPGIDRecoveryError = "Failed to acquire build queue ownership lock at \(ownerLockURL.path)."
                }
                return
            }
            reloadPersistedBuildProcessGroups()
            _ = Self.pruneDiskLogFiles(
                in: logsDirectory,
                activeNames: [],
                retainedInMemoryNames: [],
                maxRetained: maxRetainedCompletedJobs
            )
        }

        // MARK: - Synchronous Guard Snapshots (P1-1, P2-2)

        public nonisolated func activeBuildProcessesSnapshot() -> [ManagedAgentProcessSnapshot.AgentProcess] {
            let checkAlive = isProcessGroupAlive
            let (combined, pruned) = syncGuard.withLock { state -> ([ManagedAgentProcessSnapshot.AgentProcess], Bool) in
                let beforeCount = state.retainedExitedBuildProcesses.count
                state.retainedExitedBuildProcesses = state.retainedExitedBuildProcesses.filter { pgid, _ in
                    checkAlive(pgid)
                }
                let didPrune = state.retainedExitedBuildProcesses.count != beforeCount
                var list = Array(state.activeBuildProcesses.values)
                let activePIDs = Set(list.map(\.processID))
                for (pgid, entry) in state.retainedExitedBuildProcesses where !activePIDs.contains(pgid) {
                    list.append(entry)
                }
                return (list, didPrune)
            }
            if pruned {
                persistTrackedBuildProcessGroupsSync()
            }
            return combined
        }

        public nonisolated func persistedBuildProcessRecoveryError() -> String? {
            syncGuard.withLock { $0.persistedPGIDRecoveryError }
        }

        public nonisolated func installerQuitRejectionReason() -> String? {
            syncGuard.withLock { state in
                let total = state.runningCount + state.queuedCount
                guard total > 0 else { return nil }
                return "Swift build queue has \(total) unfinished job(s) (\(state.runningCount) running, \(state.queuedCount) queued)."
            }
        }

        /// Atomically checks whether the build queue is idle for an installer-initiated
        /// Quit request and, if idle, immediately closes new job admission under the same
        /// lock so no `build.submit` can slip in during earlier shutdown stages (P2-2).
        public nonisolated func tryBeginInstallerQuitShutdown() -> String? {
            syncGuard.withLock { state in
                if state.isAdmissionClosed {
                    return nil
                }
                let total = state.runningCount + state.queuedCount
                guard total == 0 else {
                    return "Swift build queue has \(total) unfinished job(s) (\(state.runningCount) running, \(state.queuedCount) queued)."
                }
                state.isAdmissionClosed = true
                return nil
            }
        }

        /// Synchronously stops accepting new builds as soon as a normal Quit is accepted.
        public nonisolated func beginShutdownAdmissionStop() {
            syncGuard.withLock { state in
                state.isAdmissionClosed = true
            }
        }

        // MARK: - Configuration (AC-1, AC-3, P2-1)

        public func currentConfiguration() -> SwiftBuildQueueConfiguration {
            configuration
        }

        public func updateConfiguration(
            maxConcurrentJobs: Int? = nil,
            configuredCompilerJobs: Int? = nil
        ) -> SwiftBuildQueueConfiguration {
            if let maxConcurrentJobs {
                guard maxConcurrentJobs >= 1 else {
                    return configuration
                }
            }
            if let configuredCompilerJobs {
                guard configuredCompilerJobs >= 0 else {
                    return configuration
                }
            }
            let nextMax = maxConcurrentJobs ?? configuration.maxConcurrentJobs
            let nextCompiler = configuredCompilerJobs ?? configuration.configuredCompilerJobs
            configuration = SwiftBuildQueueConfiguration(
                maxConcurrentJobs: nextMax,
                configuredCompilerJobs: nextCompiler,
                hostProcessorCount: configuration.hostProcessorCount
            )
            // Increasing `maxConcurrentJobs` immediately wakes eligible queued jobs;
            // decreasing preserves already-running jobs without killing them.
            scheduleEligibleJobsLocked()
            publishSnapshot()
            return configuration
        }

        // MARK: - Submission & Queries (AC-1, AC-2, AC-4)

        public func submit(
            command: [String],
            workingDirectory: String,
            workspaceKey: String? = nil,
            label: String? = nil,
            environment: [String: String] = [:],
            requestedCompilerJobs: Int? = nil,
            owner: SwiftBuildJobOwner = .localOperator
        ) throws -> (job: SwiftBuildJobRecord, queuePosition: Int?) {
            if syncGuard.withLock({ $0.isAdmissionClosed }) {
                throw SwiftBuildQueueError.hostShuttingDown
            }
            guard ownerLock.isHeld else {
                throw SwiftBuildQueueError.hostOwnershipUnavailable
            }
            if let recoveryError = syncGuard.withLock({ $0.persistedPGIDRecoveryError }) {
                throw SwiftBuildQueueError.persistedRegistryUnavailable(recoveryError)
            }
            let validated = try SwiftBuildCommandPlanner.validate(
                command: command,
                workingDirectory: workingDirectory,
                workspaceKey: workspaceKey,
                label: label,
                environment: environment,
                requestedCompilerJobs: requestedCompilerJobs,
                executableResolver: executableResolver
            )

            // Atomically verify admission is still open and increment queuedCount under
            // the same lock checked by `tryBeginInstallerQuitShutdown()` (P2-2).
            let admitted = syncGuard.withLock { state -> Bool in
                guard !state.isAdmissionClosed else { return false }
                state.queuedCount += 1
                return true
            }
            guard admitted else {
                throw SwiftBuildQueueError.hostShuttingDown
            }

            nextSequence &+= 1
            let jobID = UUID()
            let logURL = logsDirectory.appendingPathComponent(Self.jobLogFileName(for: jobID))
            let job = MutableJob(
                id: jobID,
                sequence: nextSequence,
                validated: validated,
                owner: owner,
                submittedAt: Date(),
                logURL: logURL
            )
            jobs[jobID] = job
            queuedOrder.append(jobID)
            updateSyncCounts()

            scheduleEligibleJobsLocked()
            publishSnapshot()

            let finalRecord = jobs[jobID]?.record() ?? job.record()
            let position = queuePosition(for: jobID)
            return (finalRecord, position)
        }

        public func job(id: UUID) -> (job: SwiftBuildJobRecord, queuePosition: Int?)? {
            guard var job = jobs[id] else { return nil }
            applyLiveLogStats(&job)
            return (job.record(), queuePosition(for: id))
        }

        public func snapshot() -> SwiftBuildQueueSnapshot {
            let running = runningJobIDs
                .compactMap { id -> SwiftBuildJobRecord? in
                    guard var job = jobs[id] else { return nil }
                    applyLiveLogStats(&job)
                    return job.record()
                }
                .sorted { $0.sequence < $1.sequence }
            let queued = queuedOrder.compactMap { jobs[$0]?.record() }
            let completed = completedOrder.reversed().compactMap { jobs[$0]?.record() }
            return SwiftBuildQueueSnapshot(
                configuration: configuration,
                runningJobs: running,
                queuedJobs: queued,
                recentCompletedJobs: completed
            )
        }

        public func readLogs(jobID: UUID, tailLines: Int = 200) throws -> (
            job: SwiftBuildJobRecord,
            lines: [String],
            offset: Int
        ) {
            guard var job = jobs[jobID] else {
                throw SwiftBuildQueueError.jobNotFound("Unknown build job '\(jobID.uuidString)'.")
            }
            applyLiveLogStats(&job)
            let (lines, offset) = readLogTail(from: job.logURL, tailLines: max(0, tailLines))
            return (job.record(), lines, offset)
        }

        /// Reads saved log lines appended after `sinceOffset` bytes and reports whether
        /// the log file could be recovered completely without truncation, storage error,
        /// or line-cap trimming (P2-8).
        public func readLogsSince(
            jobID: UUID,
            sinceOffset: Int,
            maxLines: Int = 5_000
        ) throws -> (
            job: SwiftBuildJobRecord,
            lines: [String],
            offset: Int,
            complete: Bool
        ) {
            guard var job = jobs[jobID] else {
                throw SwiftBuildQueueError.jobNotFound("Unknown build job '\(jobID.uuidString)'.")
            }
            applyLiveLogStats(&job)
            let record = job.record()
            guard sinceOffset >= 0 else {
                return (record, [], 0, false)
            }
            var st = stat()
            guard
                Darwin.lstat(job.logURL.path, &st) == 0,
                (st.st_mode & S_IFMT) == S_IFREG,
                let data = try? Data(contentsOf: job.logURL) else {
                let emptyClean = record.logBytes == 0 && record.logError == nil && !record.logTruncated && sinceOffset == 0
                return (record, [], 0, emptyClean)
            }
            let offset = data.count
            guard sinceOffset <= offset else {
                return (record, [], offset, false)
            }
            let slice = sinceOffset > 0 ? Data(data.dropFirst(sinceOffset)) : data
            var lines = slice.isEmpty ? [] : BoundedJobLogWriter.decodeUTF8(slice).components(separatedBy: "\n")
            if lines.last == "" {
                lines.removeLast()
            }
            var hitLineLimit = false
            if maxLines >= 0, lines.count > maxLines {
                lines = Array(lines.suffix(maxLines))
                hitLineLimit = true
            }
            let complete = !record.logTruncated && record.logError == nil && !hitLineLimit
            return (record, lines, offset, complete)
        }

        public func clearCompleted() -> Int {
            let removed = completedOrder
            completedOrder.removeAll()
            for id in removed {
                if let job = jobs.removeValue(forKey: id) {
                    _ = removeManagedLogFileIfSafe(at: job.logURL)
                }
            }
            let orphanRemoved = pruneDiskLogs(maxRetained: 0)
            publishSnapshot()
            return removed.count + orphanRemoved
        }

        // MARK: - Cancellation (AC-4, P2-3)

        public func cancel(
            jobID: UUID,
            reason: String = "user_cancelled",
            graceSeconds: TimeInterval? = nil
        ) throws -> (job: SwiftBuildJobRecord, alreadyTerminal: Bool) {
            guard var job = jobs[jobID] else {
                throw SwiftBuildQueueError.jobNotFound("Unknown build job '\(jobID.uuidString)'.")
            }
            if job.state.isTerminal {
                return (job.record(), true)
            }
            if job.state == .queued {
                queuedOrder.removeAll { $0 == jobID }
                job.state = .cancelled
                job.finishedAt = Date()
                job.cancellationReason = reason
                jobs[jobID] = job
                appendCompletedAndPrune(jobID)
                updateSyncCounts()
                let record = job.record()
                emitCompletion(jobID: jobID, record: record)
                publishSnapshot()
                return (record, false)
            }

            // Running job: mark cancel intent and signal process group.
            job.cancelRequested = true
            job.cancellationReason = reason
            jobs[jobID] = job
            let record = job.record()
            if let handle = activeHandles[jobID] {
                handle.terminate(graceSeconds ?? cancelGraceSeconds)
            }
            publishSnapshot()
            return (record, false)
        }

        // MARK: - Decoupled Subscriptions (P2-3)

        public func subscribe(
            jobID: UUID,
            includeLogs: Bool,
            tailLines: Int = 200
        ) throws -> SwiftBuildSubscription {
            guard var job = jobs[jobID] else {
                throw SwiftBuildQueueError.jobNotFound("Unknown build job '\(jobID.uuidString)'.")
            }
            applyLiveLogStats(&job)
            let record = job.record()

            if record.state.isTerminal {
                let (initialLines, snapshotOffset): ([String], Int) = if includeLogs {
                    readLogTail(from: job.logURL, tailLines: max(0, tailLines))
                } else {
                    ([], job.logBytes)
                }
                return SwiftBuildSubscription(
                    job: record,
                    initialLines: initialLines,
                    initialOffset: snapshotOffset,
                    stream: nil,
                    didLag: { false },
                    unsubscribe: { }
                )
            }

            let subscriberID = UUID()
            let laggedLock = OSAllocatedUnfairLock(initialState: false)
            var capturedContinuation: AsyncStream<SwiftBuildStreamEvent>.Continuation?
            let stream = AsyncStream<SwiftBuildStreamEvent>(bufferingPolicy: .bufferingOldest(256)) { continuation in
                capturedContinuation = continuation
            }

            // Capture the exact `deliveredBytes` watermark AND register the subscriber under
            // the same lock so lines delivered after `snapshotOffset` enter the stream while
            // the disk snapshot reads only complete lines up to `snapshotOffset` (P2-8).
            let continuation = capturedContinuation
            let snapshotOffset: Int = syncGuard.withLock { state in
                let delivered = state.liveLogStats[jobID]?.deliveredBytes ?? 0
                if let continuation {
                    state.subscribers[jobID, default: [:]][subscriberID] = SubscriberEntry(
                        id: subscriberID,
                        includeLogs: includeLogs,
                        minLogOffset: delivered,
                        continuation: continuation,
                        lagged: laggedLock
                    )
                }
                return delivered
            }

            let initialLines: [String] = if includeLogs, snapshotOffset > 0 {
                readLogTail(from: job.logURL, tailLines: max(0, tailLines), maxBytes: snapshotOffset).lines
            } else {
                []
            }

            return SwiftBuildSubscription(
                job: record,
                initialLines: initialLines,
                initialOffset: snapshotOffset,
                stream: stream,
                didLag: { laggedLock.withLock { $0 } },
                unsubscribe: { [weak self] in
                    self?.removeSubscriberSync(jobID: jobID, subscriberID: subscriberID)
                }
            )
        }

        private nonisolated func removeSubscriberSync(jobID: UUID, subscriberID: UUID) {
            let removed = syncGuard.withLock { state -> SubscriberEntry? in
                let entry = state.subscribers[jobID]?.removeValue(forKey: subscriberID)
                if state.subscribers[jobID]?.isEmpty == true {
                    state.subscribers.removeValue(forKey: jobID)
                }
                return entry
            }
            removed?.continuation.finish()
        }

        // MARK: - Shutdown (P2-2)

        /// Stops admitting new jobs, cancels queued jobs immediately, and terminates
        /// all running build process groups within the supplied grace budget.
        public func shutdown(graceSeconds: TimeInterval = 3) async {
            syncGuard.withLock { $0.isAdmissionClosed = true }
            guard !hasExecutedShutdown else { return }
            hasExecutedShutdown = true

            // Cancel all queued jobs immediately.
            let queued = queuedOrder
            queuedOrder.removeAll()
            let now = Date()
            for id in queued {
                if var job = jobs[id], job.state == .queued {
                    job.state = .cancelled
                    job.finishedAt = now
                    job.cancellationReason = "host_shutdown"
                    jobs[id] = job
                    appendCompletedAndPrune(id)
                    emitCompletion(jobID: id, record: job.record())
                }
            }
            updateSyncCounts()
            publishSnapshot()

            // Signal all active process groups concurrently.
            let running = Array(runningJobIDs)
            for id in running {
                if var job = jobs[id], !job.state.isTerminal {
                    job.cancelRequested = true
                    job.cancellationReason = "host_shutdown"
                    jobs[id] = job
                }
                activeHandles[id]?.terminate(graceSeconds)
            }

            let tasks = Array(activeTasks.values)
            for task in tasks {
                await task.value
            }

            // Terminate any surviving background descendants in retained exited build
            // process groups so Host restart cannot leave uncontrolled privileged children (P1-1).
            await terminateRetainedExitedProcessGroups(graceSeconds: min(graceSeconds, 1))
            persistTrackedBuildProcessGroupsSync()
            ownerLock.release()
            publishSnapshot()
        }

        private func terminateRetainedExitedProcessGroups(graceSeconds: TimeInterval) async {
            // Only the exclusive Host owner may signal retained PGIDs; a non-owner instance
            // exiting must never terminate another live Host's builds (P1-2).
            guard ownerLock.isHeld else { return }
            let checkAlive = isProcessGroupAlive
            let livePGIDs: [Int32] = syncGuard.withLock { state in
                state.retainedExitedBuildProcesses = state.retainedExitedBuildProcesses.filter { pgid, _ in
                    checkAlive(pgid)
                }
                return Array(state.retainedExitedBuildProcesses.keys)
            }
            guard !livePGIDs.isEmpty else { return }

            for pgid in livePGIDs {
                signalProcessGroup(pgid, SIGTERM)
            }

            let graceDeadline = ContinuousClock.now.advanced(by: .seconds(max(0.05, graceSeconds)))
            while ContinuousClock.now < graceDeadline {
                if !livePGIDs.contains(where: { checkAlive($0) }) {
                    break
                }
                try? await Task.sleep(for: .milliseconds(25))
            }

            let stubborn = livePGIDs.filter { checkAlive($0) }
            if !stubborn.isEmpty {
                for pgid in stubborn {
                    signalProcessGroup(pgid, SIGKILL)
                }
                let killDeadline = ContinuousClock.now.advanced(by: .milliseconds(250))
                while ContinuousClock.now < killDeadline {
                    if !stubborn.contains(where: { checkAlive($0) }) {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }

            syncGuard.withLock { state in
                state.retainedExitedBuildProcesses = state.retainedExitedBuildProcesses.filter { pgid, _ in
                    checkAlive(pgid)
                }
            }
        }

        // MARK: - Atomic Scheduling & Execution (P2-1)

        /// Atomically reserves concurrency slots AND workspace exclusivity before any
        /// `await` suspension point. Within a workspace, jobs run in strict FIFO order;
        /// across workspaces, the earliest queued job whose workspace is idle starts
        /// immediately when a slot is free (work-conserving).
        private func scheduleEligibleJobsLocked() {
            guard !syncGuard.withLock({ $0.isAdmissionClosed }) else { return }

            while runningJobIDs.count < configuration.maxConcurrentJobs {
                var selectedIndex: Int?
                for (index, candidateID) in queuedOrder.enumerated() {
                    guard let candidate = jobs[candidateID] else { continue }
                    if !activeWorkspaces.contains(candidate.validated.workspaceKey) {
                        selectedIndex = index
                        break
                    }
                }
                guard let index = selectedIndex else { break }

                let jobID = queuedOrder.remove(at: index)
                guard var job = jobs[jobID] else { continue }

                // Atomic reservation BEFORE any async suspension.
                activeWorkspaces.insert(job.validated.workspaceKey)
                runningJobIDs.insert(jobID)

                let launchSpec = SwiftBuildCommandPlanner.finalizeForLaunch(
                    validated: job.validated,
                    jobID: jobID,
                    configuration: configuration
                )
                job.state = .running
                job.startedAt = Date()
                job.effectiveCommand = [launchSpec.executablePath] + launchSpec.arguments
                job.effectiveCompilerJobs = launchSpec.effectiveCompilerJobs
                job.compilerJobsSource = launchSpec.compilerJobsSource
                jobs[jobID] = job
                updateSyncCounts()

                let runningRecord = job.record()
                emitStateChanged(jobID: jobID, record: runningRecord)

                let task = Task<Void, Never> { [weak self] in
                    guard let self else { return }
                    await self.runReservedJob(jobID: jobID, launchSpec: launchSpec, logURL: job.logURL)
                }
                activeTasks[jobID] = task
            }
        }

        private func runReservedJob(jobID: UUID, launchSpec: SwiftBuildLaunchSpec, logURL: URL) async {
            if let registryError = verifyPGIDRegistryWritable() {
                completeRunningJob(
                    jobID: jobID,
                    exitCode: nil,
                    errorMessage: "Failed to persist managed build process identity: \(registryError)",
                    finalLog: BoundedJobLogWriter.OutputUpdate(
                        lines: [],
                        deliveredBytes: 0,
                        persistedBytes: 0,
                        truncated: false,
                        storageError: nil
                    )
                )
                return
            }

            let logWriter = BoundedJobLogWriter(fileURL: logURL, maxBytes: maxLogBytesPerJob)
            let handle: SwiftBuildRunningProcessHandle
            do {
                handle = try processRunner.spawn(launchSpec) { [weak self] chunk in
                    let update = logWriter.append(chunk)
                    self?.deliverLogOutputSync(jobID: jobID, update: update)
                }
            } catch {
                let finalLog = logWriter.finish()
                completeRunningJob(
                    jobID: jobID,
                    exitCode: nil,
                    errorMessage: error.localizedDescription,
                    finalLog: finalLog
                )
                return
            }

            // Immediately register kernel-verifiable process identity for P1-1 denial.
            syncGuard.withLock { state in
                state.activeBuildProcesses[jobID] = .init(
                    processID: handle.processID,
                    runtimeID: handle.runtimeID
                )
            }
            let persistError = persistTrackedBuildProcessGroupsSync()
            activeHandles[jobID] = handle
            if var job = jobs[jobID] {
                job.processID = handle.processID
                jobs[jobID] = job
                emitStateChanged(jobID: jobID, record: job.record())
                publishSnapshot()
            }

            var fatalErrorMessage: String?
            if let persistError {
                fatalErrorMessage = "Failed to persist managed build process identity: \(persistError)"
                handle.terminate(cancelGraceSeconds)
            } else if jobs[jobID]?.cancelRequested == true || syncGuard.withLock({ $0.isAdmissionClosed }) {
                // Handle cancel that arrived between reservation and spawn completion.
                handle.terminate(cancelGraceSeconds)
            }

            let exitCode = await handle.waitForExit()
            let finalLog = logWriter.finish()
            completeRunningJob(
                jobID: jobID,
                exitCode: exitCode,
                errorMessage: fatalErrorMessage,
                finalLog: finalLog
            )
        }

        private nonisolated func deliverLogOutputSync(
            jobID: UUID,
            update: BoundedJobLogWriter.OutputUpdate
        ) {
            let targets = syncGuard.withLock { state -> [SubscriberEntry] in
                var stats = state.liveLogStats[jobID] ?? LiveLogStats()
                stats.deliveredBytes = max(stats.deliveredBytes, update.deliveredBytes)
                stats.persistedBytes = max(stats.persistedBytes, update.persistedBytes)
                stats.truncated = stats.truncated || update.truncated
                if stats.storageError == nil, let err = update.storageError {
                    stats.storageError = err
                }
                state.liveLogStats[jobID] = stats
                guard !update.lines.isEmpty, let jobSubs = state.subscribers[jobID] else { return [] }
                return jobSubs.values.filter { $0.includeLogs && update.deliveredBytes > $0.minLogOffset }
            }
            yieldEvent(
                .logChunk(
                    lines: update.lines,
                    offset: update.deliveredBytes,
                    truncated: update.truncated
                ),
                to: targets,
                jobID: jobID
            )
        }

        private func completeRunningJob(
            jobID: UUID,
            exitCode: Int32?,
            errorMessage: String?,
            finalLog: BoundedJobLogWriter.OutputUpdate
        ) {
            activeHandles.removeValue(forKey: jobID)
            activeTasks.removeValue(forKey: jobID)
            runningJobIDs.remove(jobID)

            // Atomically transfer from active to retained-exited under the same lock so
            // surviving same-PGID children remain denied without any gap (P1-1).
            let checkAlive = isProcessGroupAlive
            syncGuard.withLock { state in
                if
                    let entry = state.activeBuildProcesses.removeValue(forKey: jobID),
                    entry.processID > 0,
                    checkAlive(entry.processID) {
                    state.retainedExitedBuildProcesses[entry.processID] = entry
                }
            }
            persistTrackedBuildProcessGroupsSync()

            if let storageError = finalLog.storageError {
                logger.warning("Build job \(jobID.uuidString) log storage error: \(storageError)")
            }

            guard var job = jobs[jobID] else {
                syncGuard.withLock { _ = $0.liveLogStats.removeValue(forKey: jobID) }
                updateSyncCounts()
                scheduleEligibleJobsLocked()
                publishSnapshot()
                return
            }

            activeWorkspaces.remove(job.validated.workspaceKey)
            job.finishedAt = Date()
            job.exitCode = exitCode
            job.logBytes = max(job.logBytes, finalLog.persistedBytes)
            job.logTruncated = job.logTruncated || finalLog.truncated
            if job.logError == nil {
                job.logError = finalLog.storageError
            }
            job.errorMessage = errorMessage

            if job.cancelRequested {
                job.state = .cancelled
            } else if errorMessage != nil {
                job.state = .failed
            } else if let exitCode, exitCode == 0 {
                job.state = .succeeded
            } else {
                job.state = .failed
            }
            jobs[jobID] = job
            appendCompletedAndPrune(jobID)
            updateSyncCounts()

            if !finalLog.lines.isEmpty {
                deliverLogOutputSync(jobID: jobID, update: finalLog)
            }
            syncGuard.withLock { _ = $0.liveLogStats.removeValue(forKey: jobID) }
            emitCompletion(jobID: jobID, record: job.record())

            scheduleEligibleJobsLocked()
            publishSnapshot()
        }

        // MARK: - Helpers

        private func applyLiveLogStats(_ job: inout MutableJob) {
            let jobID = job.id
            if let live = syncGuard.withLock({ $0.liveLogStats[jobID] }) {
                job.logBytes = max(job.logBytes, live.persistedBytes)
                job.logTruncated = job.logTruncated || live.truncated
                if job.logError == nil {
                    job.logError = live.storageError
                }
            }
        }

        private func queuePosition(for jobID: UUID) -> Int? {
            queuedOrder.firstIndex(of: jobID).map { $0 + 1 }
        }

        private func updateSyncCounts() {
            let running = runningJobIDs.count
            let queued = queuedOrder.count
            syncGuard.withLock { state in
                state.runningCount = running
                state.queuedCount = queued
            }
        }

        private func appendCompletedAndPrune(_ jobID: UUID) {
            completedOrder.append(jobID)
            while completedOrder.count > maxRetainedCompletedJobs {
                let evictedID = completedOrder.removeFirst()
                if let evicted = jobs.removeValue(forKey: evictedID) {
                    _ = removeManagedLogFileIfSafe(at: evicted.logURL)
                }
            }
            _ = pruneDiskLogs(maxRetained: maxRetainedCompletedJobs)
        }

        /// Removes a managed build log file ONLY when this instance owns the queue lock,
        /// the file resides directly inside `logsDirectory` with a `build-job-<UUID>.log`
        /// filename, and `lstat` confirms it is a regular file (never a directory or symlink).
        /// Uses POSIX non-recursive `unlink` so a directory can never be deleted even under TOCTOU (P2-6).
        @discardableResult
        private func removeManagedLogFileIfSafe(at url: URL) -> Bool {
            guard ownerLock.isHeld else { return false }
            return Self.unlinkManagedRegularLogFile(at: url, in: logsDirectory)
        }

        @discardableResult
        private static func unlinkManagedRegularLogFile(at url: URL, in expectedDirectory: URL) -> Bool {
            guard isManagedJobLogFileName(url.lastPathComponent) else { return false }
            let parentPath = url.deletingLastPathComponent().standardizedFileURL.path
            let expectedPath = expectedDirectory.standardizedFileURL.path
            guard parentPath == expectedPath else { return false }
            var st = stat()
            guard Darwin.lstat(url.path, &st) == 0 else { return false }
            guard (st.st_mode & S_IFMT) == S_IFREG else { return false }
            return Darwin.unlink(url.path) == 0
        }

        private func pruneDiskLogs(maxRetained: Int) -> Int {
            // Only the exclusive Host owner of this stateRoot may prune orphaned disk logs;
            // another live instance or passive test coordinator must never delete active logs (P2-6).
            guard ownerLock.isHeld else { return 0 }
            var activeNames: Set<String> = []
            for id in runningJobIDs {
                if let name = jobs[id]?.logURL.lastPathComponent {
                    activeNames.insert(name)
                }
            }
            for id in queuedOrder {
                if let name = jobs[id]?.logURL.lastPathComponent {
                    activeNames.insert(name)
                }
            }
            var retainedNames: Set<String> = []
            for id in completedOrder {
                if let name = jobs[id]?.logURL.lastPathComponent {
                    retainedNames.insert(name)
                }
            }
            return Self.pruneDiskLogFiles(
                in: logsDirectory,
                activeNames: activeNames,
                retainedInMemoryNames: retainedNames,
                maxRetained: maxRetained
            )
        }

        /// Enforces the retained `build-job-<UUID>.log` cap across App restarts while never
        /// touching directories, symlinks, or unrelated `.log` files such as `other.log` (P2-6).
        private static func pruneDiskLogFiles(
            in directory: URL,
            activeNames: Set<String>,
            retainedInMemoryNames: Set<String>,
            maxRetained: Int
        ) -> Int {
            let fm = FileManager.default
            guard
                let entries = try? fm.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
                    options: [.skipsSubdirectoryDescendants]
                ) else {
                return 0
            }

            var candidates: [(url: URL, isOrphan: Bool, modified: Date)] = []
            for url in entries where isManagedJobLogFileName(url.lastPathComponent) {
                let name = url.lastPathComponent
                if activeNames.contains(name) { continue }
                guard
                    let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                    values.isSymbolicLink != true,
                    values.isRegularFile == true else {
                    continue
                }
                let isOrphan = !retainedInMemoryNames.contains(name)
                candidates.append((url, isOrphan, values.contentModificationDate ?? .distantPast))
            }

            let excess = candidates.count - max(0, maxRetained)
            guard excess > 0 else { return 0 }

            // Evict orphaned prior-run logs first (oldest-first), then oldest remaining logs.
            candidates.sort { lhs, rhs in
                if lhs.isOrphan != rhs.isOrphan {
                    return lhs.isOrphan && !rhs.isOrphan
                }
                if lhs.modified != rhs.modified {
                    return lhs.modified < rhs.modified
                }
                return lhs.url.lastPathComponent < rhs.url.lastPathComponent
            }

            var removedCount = 0
            for item in candidates.prefix(excess) where unlinkManagedRegularLogFile(at: item.url, in: directory) {
                removedCount += 1
            }
            return removedCount
        }

        private nonisolated func verifyPGIDRegistryWritable() -> String? {
            persistPGIDLock.withLock {
                guard ownerLock.isHeld else {
                    return "CtrlX build queue does not hold exclusive ownership of this state directory."
                }
                var dirSt = stat()
                guard
                    Darwin.lstat(queueRootDirectory.path, &dirSt) == 0,
                    (dirSt.st_mode & S_IFMT) == S_IFDIR,
                    Darwin.access(queueRootDirectory.path, W_OK | X_OK) == 0 else {
                    return "Build queue state directory is not writable."
                }
                var regSt = stat()
                if Darwin.lstat(persistedPGIDsURL.path, &regSt) == 0, (regSt.st_mode & S_IFMT) != S_IFREG {
                    return "Persisted build PGID registry path is not a regular file."
                }
                return nil
            }
        }

        private nonisolated func reloadPersistedBuildProcessGroups() {
            guard ownerLock.isHeld else { return }
            var regSt = stat()
            if Darwin.lstat(persistedPGIDsURL.path, &regSt) != 0 {
                if errno == ENOENT {
                    syncGuard.withLock { $0.persistedPGIDRecoveryError = nil }
                    return
                }
                let reason = "Failed to inspect persisted build PGID registry: \(String(cString: strerror(errno)))"
                syncGuard.withLock { $0.persistedPGIDRecoveryError = reason }
                logger.error("\(reason)")
                return
            }
            guard (regSt.st_mode & S_IFMT) == S_IFREG else {
                let reason = "Persisted build PGID registry path is not a regular file."
                syncGuard.withLock { $0.persistedPGIDRecoveryError = reason }
                logger.error("\(reason)")
                return
            }
            let data: Data
            do {
                data = try Data(contentsOf: persistedPGIDsURL)
            } catch {
                let reason = "Failed to read persisted build PGID registry: \(error.localizedDescription)"
                syncGuard.withLock { $0.persistedPGIDRecoveryError = reason }
                logger.error("\(reason)")
                return
            }
            let saved: [PersistedBuildProcessGroup]
            do {
                saved = try JSONDecoder().decode([PersistedBuildProcessGroup].self, from: data)
            } catch {
                let reason = "Failed to decode persisted build PGID registry: \(error.localizedDescription)"
                syncGuard.withLock { $0.persistedPGIDRecoveryError = reason }
                logger.error("\(reason)")
                return
            }
            syncGuard.withLock { $0.persistedPGIDRecoveryError = nil }
            let currentBoot = bootTimeProvider()
            var verified: [Int32: ManagedAgentProcessSnapshot.AgentProcess] = [:]
            for item in saved {
                guard item.processID > 0, item.bootTimeSeconds == currentBoot else { continue }
                guard isProcessGroupAlive(item.processID) else { continue }
                // Prevent PID-recycling false positives: if PID `pgid` itself exists as a live
                // process, its kernel runtimeID must match; if PID `pgid` has already exited
                // while `-pgid` is still alive, POSIX forbids PID reuse until the group empties.
                if let liveLeader = inspectProcess(item.processID)?.processes.first {
                    guard !item.runtimeID.isEmpty, liveLeader.runtimeID == item.runtimeID else { continue }
                }
                verified[item.processID] = .init(processID: item.processID, runtimeID: item.runtimeID)
            }
            if !verified.isEmpty {
                let toMerge = verified
                syncGuard.withLock { state in
                    for (pgid, entry) in toMerge {
                        state.retainedExitedBuildProcesses[pgid] = entry
                    }
                }
            }
            _ = persistTrackedBuildProcessGroupsSync()
        }

        @discardableResult
        private nonisolated func persistTrackedBuildProcessGroupsSync() -> String? {
            persistPGIDLock.withLock {
                guard ownerLock.isHeld else { return nil }
                // Never overwrite or erase a failed/corrupted PGID registry until repaired (P1-1).
                if let recoveryError = syncGuard.withLock({ $0.persistedPGIDRecoveryError }) {
                    return recoveryError
                }
                let currentBoot = bootTimeProvider()
                let entries: [PersistedBuildProcessGroup] = syncGuard.withLock { state in
                    var byPGID: [Int32: ManagedAgentProcessSnapshot.AgentProcess] = state.retainedExitedBuildProcesses
                    for entry in state.activeBuildProcesses.values where entry.processID > 0 {
                        byPGID[entry.processID] = entry
                    }
                    return byPGID.values
                        .sorted { $0.processID < $1.processID }
                        .map {
                            PersistedBuildProcessGroup(
                                processID: $0.processID,
                                runtimeID: $0.runtimeID,
                                bootTimeSeconds: currentBoot
                            )
                        }
                }
                if entries.isEmpty {
                    if Darwin.unlink(persistedPGIDsURL.path) != 0, errno != ENOENT {
                        let message = String(cString: strerror(errno))
                        logger.warning("Failed to remove persisted build PGID registry: \(message)")
                        return message
                    }
                    return nil
                }
                do {
                    try FileManager.default.createDirectory(
                        at: queueRootDirectory,
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                    let encoded = try JSONEncoder().encode(entries)
                    try encoded.write(to: persistedPGIDsURL, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: persistedPGIDsURL.path)
                    return nil
                } catch {
                    logger.error("Failed to persist managed build PGID registry: \(error.localizedDescription)")
                    return error.localizedDescription
                }
            }
        }

        private nonisolated func yieldEvent(
            _ event: SwiftBuildStreamEvent,
            to entries: [SubscriberEntry],
            jobID: UUID
        ) {
            var laggedIDs: [UUID] = []
            for entry in entries {
                switch entry.continuation.yield(event) {
                case .enqueued:
                    break
                case .dropped:
                    entry.lagged.withLock { $0 = true }
                    entry.continuation.finish()
                    laggedIDs.append(entry.id)
                case .terminated:
                    laggedIDs.append(entry.id)
                @unknown default:
                    break
                }
            }
            if !laggedIDs.isEmpty {
                let toRemove = laggedIDs
                syncGuard.withLock { state in
                    for subID in toRemove {
                        state.subscribers[jobID]?.removeValue(forKey: subID)
                    }
                    if state.subscribers[jobID]?.isEmpty == true {
                        state.subscribers.removeValue(forKey: jobID)
                    }
                }
            }
        }

        private func emitStateChanged(jobID: UUID, record: SwiftBuildJobRecord) {
            let entries = syncGuard.withLock { state -> [SubscriberEntry] in
                state.subscribers[jobID].map { Array($0.values) } ?? []
            }
            yieldEvent(.stateChanged(record), to: entries, jobID: jobID)
        }

        private func emitCompletion(jobID: UUID, record: SwiftBuildJobRecord) {
            let entries = syncGuard.withLock { state -> [SubscriberEntry] in
                let removed = state.subscribers.removeValue(forKey: jobID)
                return removed.map { Array($0.values) } ?? []
            }
            for entry in entries {
                if case .dropped = entry.continuation.yield(.completed(record)) {
                    entry.lagged.withLock { $0 = true }
                }
                entry.continuation.finish()
            }
        }

        private func publishSnapshot() {
            guard let onSnapshotChanged else { return }
            let snap = snapshot()
            Task { @MainActor in
                onSnapshotChanged(snap)
            }
        }

        private func readLogTail(from url: URL, tailLines: Int, maxBytes: Int? = nil) -> (lines: [String], offset: Int) {
            var st = stat()
            guard
                Darwin.lstat(url.path, &st) == 0,
                (st.st_mode & S_IFMT) == S_IFREG,
                var data = try? Data(contentsOf: url) else {
                return ([], 0)
            }
            if let maxBytes, data.count > maxBytes {
                data = data.prefix(max(0, maxBytes))
            }
            let offset = data.count
            guard tailLines > 0, !data.isEmpty else {
                return ([], offset)
            }
            var lines = BoundedJobLogWriter.decodeUTF8(data).components(separatedBy: "\n")
            if lines.last == "" {
                lines.removeLast()
            }
            if lines.count > tailLines {
                lines = Array(lines.suffix(tailLines))
            }
            return (lines, offset)
        }
    }
#endif

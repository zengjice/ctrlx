import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation
#if os(macOS)
    import Darwin.membership
#endif

public enum AntigravityDaemonEndpointLookupResult: Sendable, Equatable {
    case found(AntigravityLSEndpoint)
    /// Process identity or active conversation ownership contradicted the target.
    /// Callers must fail closed and never fall back to TUI `/rename`.
    case conversationMismatch(reason: String)
    /// Daemon discovery is unavailable for this process instance (e.g. shared
    /// server mode, older CLI, or missing discovery metadata). TUI fallback is safe.
    case unavailable(reason: String)
}

public enum AntigravityProcessEndpointLookupResult: Sendable, Equatable {
    case found(AntigravityLSEndpoint)
    /// Process identity changed or exited; callers must fail closed without
    /// falling back to a cold subprocess or caching stale catalog data.
    case processMismatch(reason: String)
    /// Process loopback LS metadata is unavailable (e.g. shared server mode,
    /// non-macOS, or daemon file not yet written). Subprocess fallback is safe.
    case unavailable(reason: String)
}

public enum AntigravityPresenceOwnershipState: Sendable, Equatable {
    case verified(String)
    /// Process exited/changed, holds multiple/ambiguous presence files,
    /// another process holds a competing lock, or the FD scan could not prove uniqueness.
    case unknown
    /// Process is alive with matching runtimeID and holds no presence lock under
    /// `<configurationRoot>/antigravity-cli/presence`.
    case none
}

@DependencyClient
public struct AntigravityLSEndpointDiscoveryClient: Sendable {
    public var discover: @Sendable (
        _ processID: String,
        _ runtimeID: String,
        _ conversationID: String,
        _ configurationRoot: String
    ) async -> AntigravityDaemonEndpointLookupResult = { _, _, _, _ in
        .unavailable(reason: "Antigravity ConversationService endpoint is unavailable for this process instance.")
    }

    public var verifyAtLaunch: @Sendable (
        _ processID: String,
        _ runtimeID: String,
        _ conversationID: String,
        _ configurationRoot: String,
        _ endpoint: AntigravityLSEndpoint
    ) -> Bool = { _, _, _, _, _ in
        true
    }

    public var livePresence: @Sendable (
        _ processID: String,
        _ runtimeID: String,
        _ configurationRoot: String
    ) async -> AntigravityPresenceOwnershipState = { _, _, _ in
        .unknown
    }

    /// Process-scoped read-only loopback LS discovery (does not require an
    /// active conversation presence lock, so freshly started tabs before their
    /// first message can still read models from their embedded Language Server).
    public var discoverProcess: @Sendable (
        _ processID: String,
        _ runtimeID: String,
        _ configurationRoot: String
    ) async -> AntigravityProcessEndpointLookupResult = { _, _, _ in
        .unavailable(reason: "Antigravity LanguageServer endpoint is unavailable for this process instance.")
    }

    /// Checks whether the target PID still matches its original `runtimeID`.
    public var isProcessAlive: @Sendable (
        _ processID: String,
        _ runtimeID: String
    ) -> Bool = { _, _ in
        true
    }
}

extension AntigravityLSEndpointDiscoveryClient: DependencyKey {
    public static let testValue = Self(
        discover: { _, _, _, _ in
            .unavailable(reason: "Antigravity ConversationService endpoint is unavailable for this process instance.")
        },
        verifyAtLaunch: { _, _, _, _, _ in
            true
        },
        livePresence: { _, _, _ in
            .unknown
        },
        discoverProcess: { _, _, _ in
            .unavailable(reason: "Antigravity LanguageServer endpoint is unavailable for this process instance.")
        },
        isProcessAlive: { _, _ in
            true
        }
    )

    public static let liveValue = Self(
        discover: { processID, runtimeID, conversationID, configurationRoot in
            #if os(macOS)
                await Task.detached(priority: .userInitiated) {
                    AntigravityDaemonDiscovery.discover(
                        processID: processID,
                        runtimeID: runtimeID,
                        conversationID: conversationID,
                        configurationRoot: configurationRoot
                    )
                }.value
            #else
                return .unavailable(reason: "Antigravity loopback discovery is only available on macOS.")
            #endif
        },
        verifyAtLaunch: { processID, runtimeID, conversationID, configurationRoot, endpoint in
            #if os(macOS)
                return AntigravityDaemonDiscovery.verifyAtLaunch(
                    processID: processID,
                    runtimeID: runtimeID,
                    conversationID: conversationID,
                    configurationRoot: configurationRoot,
                    endpoint: endpoint
                )
            #else
                return false
            #endif
        },
        livePresence: { processID, runtimeID, configurationRoot in
            #if os(macOS)
                await Task.detached(priority: .userInitiated) {
                    AntigravityDaemonDiscovery.livePresenceOwnership(
                        processID: processID,
                        runtimeID: runtimeID,
                        configurationRoot: configurationRoot
                    )
                }.value
            #else
                return .unknown
            #endif
        },
        discoverProcess: { processID, runtimeID, configurationRoot in
            #if os(macOS)
                await Task.detached(priority: .userInitiated) {
                    AntigravityDaemonDiscovery.discoverForProcess(
                        processID: processID,
                        runtimeID: runtimeID,
                        configurationRoot: configurationRoot
                    )
                }.value
            #else
                return .unavailable(reason: "Antigravity loopback discovery is only available on macOS.")
            #endif
        },
        isProcessAlive: { processID, runtimeID in
            #if os(macOS)
                guard let pid = Int32(processID), pid > 1 else { return false }
                return AntigravityDaemonDiscovery.processRuntimeID(pid: pid) == runtimeID
            #else
                return true
            #endif
        }
    )
}

#if os(macOS)
    public enum AntigravityDaemonDiscovery {
        private struct DiscoveryFile: Decodable {
            let pid: Int32
            let httpPort: Int
            let csrfToken: String
            let subclientType: String?
        }

        struct PresenceCandidate: Equatable {
            let sessionID: String
            let device: UInt32
            let inode: UInt64
            var hasFlockFlag: Bool

            func sameFile(as other: Self) -> Bool {
                sessionID == other.sessionID && device == other.device && inode == other.inode
            }
        }

        enum RawPresenceInspection: Equatable {
            case unique(PresenceCandidate)
            case none
            case ambiguous
        }

        enum VnodePresenceScanResult: Equatable {
            case snapshot(RawPresenceInspection)
            case retryable
            case failed
        }

        package enum VnodePathProbeResult: Equatable, Sendable {
            case vnode(openFlags: UInt32, mode: UInt16, device: UInt32, inode: UInt64, path: String?)
            case error(Int32)
            case shortRead
        }

        package enum VnodeInfoProbeResult: Equatable, Sendable {
            case vnode(openFlags: UInt32, mode: UInt16)
            case error(Int32)
            case shortRead
        }

        package enum VnodePathInspectionFailureAction: Equatable, Sendable {
            case skip(permissionDenied: Bool)
            case retryable
            case failed
        }

        private enum LockOwnership {
            case ownedByTarget
            case unlocked
            case competingOrAmbiguous
        }

        private struct ProcessFDInspection: Equatable {
            let loopbackHosts: Set<String>
            let presence: RawPresenceInspection
        }

        private enum FDScanResult {
            case snapshot(ProcessFDInspection)
            case retryable
            case failed
        }

        /// XNU `FHASLOCK` (`fg_flag` in `sys/fcntl.h`): set on an open file description
        /// once it has acquired a BSD `flock`. Combined with `F_GETLK == F_WRLCK` and
        /// same-UID `PROC_PIDFDVNODEINFO` competitor verification, proves exclusive lock ownership.
        private static let fhaslockFlag: UInt32 = 0x4000
        private static let maxDiscoveryFileBytes = 65_536
        private static let maxFileDescriptors = 65_536
        private static let unavailableReason = "Antigravity ConversationService endpoint is unavailable for this process instance."

        /// Verifies the exclusive active conversation owned by `processID`/`runtimeID`
        /// via kernel FD and lock-holder checks. Used by both daemon discovery and
        /// Channel B / process session identity checks.
        public static func livePresenceOwnership(
            processID: String,
            runtimeID: String,
            configurationRoot: String
        ) -> AntigravityPresenceOwnershipState {
            verifyPresenceOwnership(
                processID: processID,
                runtimeID: runtimeID,
                configurationRoot: configurationRoot,
                attempts: 8,
                pauseMicroseconds: 500,
                requireStableReinspection: true
            )
        }

        /// Fast synchronous launch-boundary presence ownership check.
        public static func livePresenceOwnershipAtLaunch(
            processID: String,
            runtimeID: String,
            configurationRoot: String
        ) -> AntigravityPresenceOwnershipState {
            verifyPresenceOwnership(
                processID: processID,
                runtimeID: runtimeID,
                configurationRoot: configurationRoot,
                attempts: 4,
                pauseMicroseconds: 0,
                requireStableReinspection: false
            )
        }

        private static func verifyPresenceOwnership(
            processID: String,
            runtimeID: String,
            configurationRoot: String,
            attempts: Int,
            pauseMicroseconds: useconds_t,
            requireStableReinspection: Bool
        ) -> AntigravityPresenceOwnershipState {
            guard
                !Task.isCancelled,
                let pid = Int32(processID), pid > 1,
                configurationRoot.hasPrefix("/"),
                !configurationRoot.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                processRuntimeID(pid: pid) == runtimeID else {
                return .unknown
            }
            let presenceDir = URL(fileURLWithPath: configurationRoot)
                .resolvingSymlinksInPath()
                .appendingPathComponent("antigravity-cli/presence")
                .resolvingSymlinksInPath()
            guard
                let before = stableInspectProcessFDs(
                    pid: pid,
                    expectedPort: nil,
                    presenceDirectory: presenceDir,
                    attempts: attempts,
                    pauseMicroseconds: pauseMicroseconds
                ) else {
                return .unknown
            }
            let resolved: AntigravityPresenceOwnershipState
            switch before.presence {
            case let .unique(candidate):
                let lockPath = presenceDir.appendingPathComponent(candidate.sessionID + ".lock").path
                switch verifyExclusiveLockOwner(
                    pid: pid,
                    path: lockPath,
                    device: candidate.device,
                    inode: candidate.inode,
                    targetHasFlockFlag: candidate.hasFlockFlag
                ) {
                case .ownedByTarget:
                    resolved = .verified(candidate.sessionID)
                case .unlocked:
                    resolved = .none
                case .competingOrAmbiguous:
                    return .unknown
                }
            case .none:
                resolved = .none
            case .ambiguous:
                return .unknown
            }
            guard !Task.isCancelled, processRuntimeID(pid: pid) == runtimeID else {
                return .unknown
            }
            if requireStableReinspection {
                guard
                    let after = stableInspectProcessFDs(
                        pid: pid,
                        expectedPort: nil,
                        presenceDirectory: presenceDir,
                        attempts: attempts,
                        pauseMicroseconds: pauseMicroseconds
                    ), after == before else {
                    return .unknown
                }
            }
            return resolved
        }

        static func discover(
            processID: String,
            runtimeID: String,
            conversationID: String,
            configurationRoot: String
        ) -> AntigravityDaemonEndpointLookupResult {
            guard
                !Task.isCancelled,
                let pid = Int32(processID), pid > 1,
                UUID(uuidString: conversationID) != nil,
                configurationRoot.hasPrefix("/"),
                !configurationRoot.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return .unavailable(reason: unavailableReason)
            }
            guard processRuntimeID(pid: pid) == runtimeID else {
                return .conversationMismatch(reason: "The Agent process changed.")
            }

            let resolvedRoot = URL(fileURLWithPath: configurationRoot).resolvingSymlinksInPath()
            let daemonDir = resolvedRoot.appendingPathComponent("antigravity-cli/daemon")
            let presenceDir = resolvedRoot.appendingPathComponent("antigravity-cli/presence").resolvingSymlinksInPath()

            // Read daemon metadata without early-returning so conversation ownership
            // is ALWAYS verified before allowing fallback to Channel B TUI `/rename` (R1).
            let candidate = readMatchingDiscoveryFile(pid: pid, daemonDirectory: daemonDir)
            guard
                let before = stableInspectProcessFDs(
                    pid: pid,
                    expectedPort: candidate.map { UInt16($0.httpPort) },
                    presenceDirectory: presenceDir,
                    attempts: 8,
                    pauseMicroseconds: 500
                ) else {
                return .conversationMismatch(reason: "The active Antigravity conversation could not be verified.")
            }

            switch before.presence {
            case let .unique(presence):
                let lockPath = presenceDir.appendingPathComponent(presence.sessionID + ".lock").path
                switch verifyExclusiveLockOwner(
                    pid: pid,
                    path: lockPath,
                    device: presence.device,
                    inode: presence.inode,
                    targetHasFlockFlag: presence.hasFlockFlag
                ) {
                case .ownedByTarget:
                    guard presence.sessionID.caseInsensitiveCompare(conversationID) == .orderedSame else {
                        return .conversationMismatch(reason: "The active Antigravity conversation changed.")
                    }
                case .unlocked:
                    if candidate != nil, !before.loopbackHosts.isEmpty {
                        return .conversationMismatch(reason: "The active Antigravity conversation could not be verified.")
                    }
                    guard !Task.isCancelled, processRuntimeID(pid: pid) == runtimeID else {
                        return .conversationMismatch(reason: "The Agent process changed.")
                    }
                    return .unavailable(reason: unavailableReason)
                case .competingOrAmbiguous:
                    return .conversationMismatch(reason: "The active Antigravity conversation could not be verified.")
                }
            case .ambiguous:
                return .conversationMismatch(reason: "The active Antigravity conversation could not be verified.")
            case .none:
                if candidate != nil, !before.loopbackHosts.isEmpty {
                    return .conversationMismatch(reason: "The active Antigravity conversation could not be verified.")
                }
                guard !Task.isCancelled, processRuntimeID(pid: pid) == runtimeID else {
                    return .conversationMismatch(reason: "The Agent process changed.")
                }
                return .unavailable(reason: unavailableReason)
            }

            guard let candidate, !before.loopbackHosts.isEmpty else {
                guard !Task.isCancelled, processRuntimeID(pid: pid) == runtimeID else {
                    return .conversationMismatch(reason: "The Agent process changed.")
                }
                return .unavailable(reason: unavailableReason)
            }

            guard
                !Task.isCancelled,
                processRuntimeID(pid: pid) == runtimeID,
                let after = stableInspectProcessFDs(
                    pid: pid,
                    expectedPort: UInt16(candidate.httpPort),
                    presenceDirectory: presenceDir,
                    attempts: 8,
                    pauseMicroseconds: 500
                ),
                after == before else {
                return .conversationMismatch(reason: "The active Antigravity conversation or process changed.")
            }
            let host = before.loopbackHosts.contains("127.0.0.1") ? "127.0.0.1" : "[::1]"
            guard let endpoint = AntigravityLSEndpoint(address: "\(host):\(candidate.httpPort)", csrfToken: candidate.csrfToken) else {
                return .unavailable(reason: unavailableReason)
            }
            return .found(endpoint)
        }

        /// Verifies that `processID`/`runtimeID` owns a matching `daemon/cli_<port>.json`
        /// file and actively listens on that loopback TCP port, without requiring a
        /// conversation presence lock. Intended strictly for read-only process-level
        /// queries such as `GetAvailableModels`.
        static func discoverForProcess(
            processID: String,
            runtimeID: String,
            configurationRoot: String
        ) -> AntigravityProcessEndpointLookupResult {
            guard
                !Task.isCancelled,
                let pid = Int32(processID), pid > 1,
                configurationRoot.hasPrefix("/"),
                !configurationRoot.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return .unavailable(reason: unavailableReason)
            }
            guard processRuntimeID(pid: pid) == runtimeID else {
                return .processMismatch(reason: "The Agent process changed.")
            }

            let resolvedRoot = URL(fileURLWithPath: configurationRoot).resolvingSymlinksInPath()
            let daemonDir = resolvedRoot.appendingPathComponent("antigravity-cli/daemon")
            guard let candidate = readMatchingDiscoveryFile(pid: pid, daemonDirectory: daemonDir) else {
                guard !Task.isCancelled, processRuntimeID(pid: pid) == runtimeID else {
                    return .processMismatch(reason: "The Agent process changed.")
                }
                return .unavailable(reason: unavailableReason)
            }
            let expectedPort = UInt16(candidate.httpPort)
            guard
                let beforeHosts = inspectProcessLoopbackListenHosts(pid: pid, expectedPort: expectedPort),
                !beforeHosts.isEmpty else {
                guard !Task.isCancelled, processRuntimeID(pid: pid) == runtimeID else {
                    return .processMismatch(reason: "The Agent process changed.")
                }
                return .unavailable(reason: unavailableReason)
            }
            guard
                !Task.isCancelled,
                processRuntimeID(pid: pid) == runtimeID,
                let afterHosts = inspectProcessLoopbackListenHosts(pid: pid, expectedPort: expectedPort),
                afterHosts == beforeHosts else {
                return .processMismatch(reason: "The Agent process changed.")
            }
            let host = beforeHosts.contains("127.0.0.1") ? "127.0.0.1" : "[::1]"
            guard let endpoint = AntigravityLSEndpoint(address: "\(host):\(candidate.httpPort)", csrfToken: candidate.csrfToken) else {
                return .unavailable(reason: unavailableReason)
            }
            return .found(endpoint)
        }

        private static func inspectProcessLoopbackListenHosts(pid: Int32, expectedPort: UInt16) -> Set<String>? {
            let stride = MemoryLayout<proc_fdinfo>.stride
            let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard needed > 0 else { return nil }
            let slotCount = min(max(Int(needed) / stride * 2, 4_096), maxFileDescriptors)
            var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: slotCount)
            let capacity = descriptors.count * stride
            let size = descriptors.withUnsafeMutableBytes {
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
            }
            guard size > 0, size < capacity, Int(size) % stride == 0 else { return nil }
            let count = Int(size) / stride
            var loopbackHosts = Set<String>()
            for descriptor in descriptors.prefix(count) where descriptor.proc_fdtype == PROX_FDTYPE_SOCKET {
                var sock = socket_fdinfo()
                let sockSize = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &sock, sockSize) == sockSize else {
                    continue
                }
                if let host = matchingLoopbackListenHost(sock, expectedPort: expectedPort) {
                    loopbackHosts.insert(host)
                }
            }
            return loopbackHosts
        }

        static func verifyAtLaunch(
            processID: String,
            runtimeID: String,
            conversationID: String,
            configurationRoot: String,
            endpoint: AntigravityLSEndpoint
        ) -> Bool {
            guard
                let pid = Int32(processID), pid > 1,
                UUID(uuidString: conversationID) != nil,
                configurationRoot.hasPrefix("/"),
                !configurationRoot.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                let expected = parseEndpointHostAndPort(endpoint.address),
                processRuntimeID(pid: pid) == runtimeID else {
                return false
            }
            let presenceDir = URL(fileURLWithPath: configurationRoot)
                .resolvingSymlinksInPath()
                .appendingPathComponent("antigravity-cli/presence")
                .resolvingSymlinksInPath()
            guard
                let inspection = stableInspectProcessFDs(
                    pid: pid,
                    expectedPort: expected.port,
                    presenceDirectory: presenceDir,
                    attempts: 4,
                    pauseMicroseconds: 0
                ),
                inspection.loopbackHosts.contains(expected.host),
                case let .unique(presence) = inspection.presence,
                presence.sessionID.caseInsensitiveCompare(conversationID) == .orderedSame else {
                return false
            }
            let lockPath = presenceDir.appendingPathComponent(presence.sessionID + ".lock").path
            guard
                verifyExclusiveLockOwner(
                    pid: pid,
                    path: lockPath,
                    device: presence.device,
                    inode: presence.inode,
                    targetHasFlockFlag: presence.hasFlockFlag
                ) == .ownedByTarget,
                processRuntimeID(pid: pid) == runtimeID else {
                return false
            }
            return true
        }

        private static func parseEndpointHostAndPort(_ address: String) -> (host: String, port: UInt16)? {
            guard
                let components = URLComponents(string: "http://\(address)"),
                let rawHost = components.host?.lowercased(),
                let portInt = components.port,
                let port = UInt16(exactly: portInt),
                port > 0 else {
                return nil
            }
            switch rawHost {
            case "127.0.0.1":
                return ("127.0.0.1", port)
            case "::1",
                 "[::1]":
                return ("[::1]", port)
            default:
                return nil
            }
        }

        private static func readMatchingDiscoveryFile(pid: Int32, daemonDirectory: URL) -> DiscoveryFile? {
            let owner = getuid()
            let dirFD = Darwin.open(daemonDirectory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard dirFD >= 0 else { return nil }
            defer { Darwin.close(dirFD) }

            var dirStat = stat()
            guard
                fstat(dirFD, &dirStat) == 0,
                dirStat.st_mode & S_IFMT == S_IFDIR,
                dirStat.st_uid == owner,
                dirStat.st_mode & 0o077 == 0,
                onlyOwnerCanAccess(dirFD, owner: owner) else {
                return nil
            }

            let dupFD = dup(dirFD)
            guard dupFD >= 0 else { return nil }
            guard let dirStream = fdopendir(dupFD) else {
                Darwin.close(dupFD)
                return nil
            }
            defer { closedir(dirStream) }

            var matched: DiscoveryFile?
            while let entryPtr = readdir(dirStream) {
                var nameBuf = entryPtr.pointee.d_name
                let name = withUnsafePointer(to: &nameBuf) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                        String(cString: $0)
                    }
                }
                guard let filePort = parseCLIDiscoveryFilenamePort(name) else { continue }

                let fileFD = openat(dirFD, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard fileFD >= 0 else { continue }
                defer { Darwin.close(fileFD) }

                var fileStat = stat()
                guard
                    fstat(fileFD, &fileStat) == 0,
                    fileStat.st_mode & S_IFMT == S_IFREG,
                    fileStat.st_uid == owner,
                    fileStat.st_mode & 0o077 == 0,
                    onlyOwnerCanAccess(fileFD, owner: owner),
                    fileStat.st_size > 0,
                    fileStat.st_size <= maxDiscoveryFileBytes else {
                    continue
                }

                guard let data = readBoundedFile(fd: fileFD, limit: maxDiscoveryFileBytes) else { continue }
                guard let decoded = try? JSONDecoder().decode(DiscoveryFile.self, from: data) else { continue }
                guard decoded.pid == pid else { continue }

                let token = decoded.csrfToken.trimmingCharacters(in: .whitespacesAndNewlines)
                guard
                    decoded.subclientType == "cli",
                    decoded.httpPort == filePort,
                    !token.isEmpty,
                    !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    return nil
                }
                guard matched == nil else {
                    // Ambiguous: more than one discovery file claims this PID.
                    return nil
                }
                matched = DiscoveryFile(
                    pid: decoded.pid,
                    httpPort: decoded.httpPort,
                    csrfToken: token,
                    subclientType: decoded.subclientType
                )
            }
            return matched
        }

        static func parseCLIDiscoveryFilenamePort(_ name: String) -> Int? {
            guard name.hasPrefix("cli_"), name.hasSuffix(".json") else { return nil }
            let digits = name.dropFirst(4).dropLast(5)
            guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return nil }
            guard let port = Int(digits), (1...65_535).contains(port), String(port) == digits else { return nil }
            return port
        }

        private static func readBoundedFile(fd: Int32, limit: Int) -> Data? {
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while true {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count < 0 {
                    if errno == EINTR {
                        continue
                    }
                    return nil
                }
                if count == 0 {
                    break
                }
                if data.count + count > limit {
                    return nil
                }
                data.append(contentsOf: buffer.prefix(count))
            }
            return data.isEmpty ? nil : data
        }

        private static func stableInspectProcessFDs(
            pid: Int32,
            expectedPort: UInt16?,
            presenceDirectory: URL,
            attempts: Int,
            pauseMicroseconds: useconds_t
        ) -> ProcessFDInspection? {
            for attempt in 0..<max(1, attempts) {
                switch inspectProcessFDs(pid: pid, expectedPort: expectedPort, presenceDirectory: presenceDirectory) {
                case let .snapshot(inspection):
                    return inspection
                case .retryable:
                    if pauseMicroseconds > 0, attempt + 1 < attempts {
                        usleep(pauseMicroseconds)
                    }
                    continue
                case .failed:
                    return nil
                }
            }
            return nil
        }

        private static func inspectProcessFDs(
            pid: Int32,
            expectedPort: UInt16?,
            presenceDirectory: URL
        ) -> FDScanResult {
            let stride = MemoryLayout<proc_fdinfo>.stride
            let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard needed > 0 else { return .failed }
            let slotCount = min(max(Int(needed) / stride * 2, 4_096), maxFileDescriptors)
            var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: slotCount)
            let capacity = descriptors.count * stride
            let size = descriptors.withUnsafeMutableBytes {
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
            }
            guard size > 0, size < capacity, Int(size) % stride == 0 else { return .failed }

            let activeDescriptors = descriptors.prefix(Int(size) / stride)
            var loopbackHosts = Set<String>()
            if let expectedPort {
                for descriptor in activeDescriptors where descriptor.proc_fdtype == PROX_FDTYPE_SOCKET {
                    var sock = socket_fdinfo()
                    let sockSize = Int32(MemoryLayout<socket_fdinfo>.size)
                    guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &sock, sockSize) == sockSize else {
                        continue
                    }
                    if let host = matchingLoopbackListenHost(sock, expectedPort: expectedPort) {
                        loopbackHosts.insert(host)
                    }
                }
            }
            switch scanVnodePresence(
                pid: pid,
                descriptors: activeDescriptors,
                presenceDirectory: presenceDirectory
            ) {
            case let .snapshot(presence):
                return .snapshot(ProcessFDInspection(loopbackHosts: loopbackHosts, presence: presence))
            case .retryable:
                return .retryable
            case .failed:
                return .failed
            }
        }

        package static func inspectVnodePath(pid: Int32, fd: Int32) -> VnodePathProbeResult {
            var info = vnode_fdinfowithpath()
            let infoSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            errno = 0
            let read = proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, &info, infoSize)
            if read == infoSize {
                let path = withUnsafeBytes(of: info.pvip.vip_path) {
                    String(bytes: $0.prefix(while: { $0 != 0 }), encoding: .utf8)
                }
                return .vnode(
                    openFlags: info.pfi.fi_openflags,
                    mode: info.pvip.vip_vi.vi_stat.vst_mode,
                    device: info.pvip.vip_vi.vi_stat.vst_dev,
                    inode: info.pvip.vip_vi.vi_stat.vst_ino,
                    path: path
                )
            }
            if read > 0 {
                return .shortRead
            }
            return .error(errno)
        }

        package static func inspectVnodeInfo(pid: Int32, fd: Int32) -> VnodeInfoProbeResult {
            var info = vnode_fdinfo()
            let infoSize = Int32(MemoryLayout<vnode_fdinfo>.size)
            errno = 0
            let read = proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEINFO, &info, infoSize)
            if read == infoSize {
                return .vnode(openFlags: info.pfi.fi_openflags, mode: info.pvi.vi_stat.vst_mode)
            }
            if read > 0 {
                return .shortRead
            }
            return .error(errno)
        }

        /// Classifies a `PROC_PIDFDVNODEPATHINFO` failure. `ENOENT` and `EPERM`
        /// re-probe `PROC_PIDFDVNODEINFO` so revoked/restricted or non-writable
        /// vnodes are skipped while live writable regular files remain fail-closed.
        package static func vnodePathInspectionFailureAction(
            pid: Int32,
            fd: Int32,
            errorCode: Int32?,
            vnodeInfoProbe: (Int32, Int32) -> VnodeInfoProbeResult = inspectVnodeInfo
        ) -> VnodePathInspectionFailureAction {
            guard let errorCode else {
                return .retryable
            }
            if errorCode == ESRCH {
                return .failed
            }
            guard errorCode == ENOENT || errorCode == EPERM else {
                return .retryable
            }
            switch vnodeInfoProbe(pid, fd) {
            case let .vnode(openFlags, mode):
                let isWritableRegular = (openFlags & UInt32(FWRITE)) != 0
                    && (mode & UInt16(S_IFMT)) == UInt16(S_IFREG)
                if isWritableRegular {
                    return .retryable
                }
                return .skip(permissionDenied: errorCode == EPERM)
            case let .error(secondaryCode):
                if secondaryCode == ESRCH {
                    return .failed
                }
                if secondaryCode == ENOENT || secondaryCode == EPERM {
                    return .skip(permissionDenied: errorCode == EPERM || secondaryCode == EPERM)
                }
                return .retryable
            case .shortRead:
                return .retryable
            }
        }

        static func scanVnodePresence(
            pid: Int32,
            descriptors: ArraySlice<proc_fdinfo>,
            presenceDirectory: URL,
            vnodePathProbe: (Int32, Int32) -> VnodePathProbeResult = inspectVnodePath,
            vnodeInfoProbe: (Int32, Int32) -> VnodeInfoProbeResult = inspectVnodeInfo
        ) -> VnodePresenceScanResult {
            var foundPresence: PresenceCandidate?
            var presenceAmbiguous = false
            var readablePathVnodeCount = 0
            var permissionDeniedVnodeCount = 0

            for descriptor in descriptors where descriptor.proc_fdtype == PROX_FDTYPE_VNODE {
                let openFlags: UInt32
                let mode: UInt16
                let device: UInt32
                let inode: UInt64
                let path: String?
                switch vnodePathProbe(pid, descriptor.proc_fd) {
                case let .vnode(flags, vnodeMode, dev, ino, vnodePath):
                    openFlags = flags
                    mode = vnodeMode
                    device = dev
                    inode = ino
                    path = vnodePath.flatMap { $0.isEmpty ? nil : $0 }
                    if path != nil {
                        readablePathVnodeCount += 1
                    }
                case let .error(code):
                    switch vnodePathInspectionFailureAction(
                        pid: pid,
                        fd: descriptor.proc_fd,
                        errorCode: code,
                        vnodeInfoProbe: vnodeInfoProbe
                    ) {
                    case let .skip(permissionDenied):
                        if permissionDenied {
                            permissionDeniedVnodeCount += 1
                        }
                        continue
                    case .retryable:
                        return .retryable
                    case .failed:
                        return .failed
                    }
                case .shortRead:
                    return .retryable
                }

                guard
                    openFlags & UInt32(FWRITE) != 0,
                    mode & UInt16(S_IFMT) == UInt16(S_IFREG) else {
                    continue
                }
                guard let path else {
                    return .retryable
                }
                let file = URL(fileURLWithPath: path)
                let stem = file.deletingPathExtension().lastPathComponent
                guard
                    file.pathExtension == "lock",
                    UUID(uuidString: stem) != nil,
                    file.deletingLastPathComponent().resolvingSymlinksInPath().path == presenceDirectory.path else {
                    continue
                }
                let candidate = PresenceCandidate(
                    sessionID: stem,
                    device: device,
                    inode: inode,
                    hasFlockFlag: (openFlags & fhaslockFlag) != 0
                )
                if var existing = foundPresence {
                    if existing.sameFile(as: candidate) {
                        existing.hasFlockFlag = existing.hasFlockFlag || candidate.hasFlockFlag
                        foundPresence = existing
                    } else {
                        presenceAmbiguous = true
                    }
                } else {
                    foundPresence = candidate
                }
            }

            if permissionDeniedVnodeCount > 0, readablePathVnodeCount == 0 {
                return .failed
            }
            if presenceAmbiguous {
                return .snapshot(.ambiguous)
            }
            if let foundPresence {
                return .snapshot(.unique(foundPresence))
            }
            return .snapshot(.none)
        }

        private static func matchingLoopbackListenHost(_ info: socket_fdinfo, expectedPort: UInt16) -> String? {
            guard info.psi.soi_kind == SOCKINFO_TCP else { return nil }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { return nil }
            let localPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            guard localPort == expectedPort else { return nil }

            let family = info.psi.soi_family
            if family == AF_INET {
                let addr = tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr
                return addr == in_addr_t(INADDR_LOOPBACK).bigEndian ? "127.0.0.1" : nil
            }
            if family == AF_INET6 {
                let bytes: [UInt8] = withUnsafeBytes(of: tcp.tcpsi_ini.insi_laddr.ina_6) { Array($0) }
                guard bytes.count == 16 else { return nil }
                // Exact IPv6 loopback (::1)
                if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
                    return "[::1]"
                }
                // IPv4-mapped IPv6 loopback (::ffff:127.0.0.1)
                if
                    bytes.prefix(10).allSatisfy({ $0 == 0 }) &&
                    bytes[10] == 0xFF && bytes[11] == 0xFF &&
                    bytes[12] == 127 && bytes[13] == 0 && bytes[14] == 0 && bytes[15] == 1 {
                    return "127.0.0.1"
                }
            }
            return nil
        }

        /// Proves that `pid` itself is the exclusive `F_WRLCK` owner of `path` (`device`, `inode`) (R3):
        /// - POSIX `fcntl` record locks (`l_pid > 0`): directly verifies `l_pid == pid`.
        /// - BSD `flock` OFD locks (`l_pid == -1`, used by `agy`): requires both `FHASLOCK`
        ///   on `pid`'s open file description AND same-UID FD inspection proving no other
        ///   live process holds a `FHASLOCK` file description on `(device, inode)`.
        private static func verifyExclusiveLockOwner(
            pid: Int32,
            path: String,
            device: UInt32,
            inode: UInt64,
            targetHasFlockFlag: Bool
        ) -> LockOwnership {
            let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return .unlocked }
            defer { Darwin.close(fd) }
            var info = stat()
            guard
                fstat(fd, &info) == 0,
                info.st_mode & S_IFMT == S_IFREG,
                info.st_uid == getuid(),
                UInt32(bitPattern: info.st_dev) == device,
                info.st_ino == inode else {
                return .unlocked
            }
            var lock = flock()
            lock.l_type = Int16(F_RDLCK)
            lock.l_whence = Int16(SEEK_SET)
            guard fcntl(fd, F_GETLK, &lock) == 0, lock.l_type == F_WRLCK else {
                return .unlocked
            }

            if lock.l_pid > 0 {
                return lock.l_pid == pid ? .ownedByTarget : .competingOrAmbiguous
            }
            // BSD `flock` OFD lock (`l_pid == -1`): target FD must have FHASLOCK set.
            guard targetHasFlockFlag else { return .competingOrAmbiguous }

            // Close the sticky-FHASLOCK (LOCK_EX -> LOCK_UN) competitor loophole:
            // confirm no other live same-UID process holds a FHASLOCK FD on `(device, inode)`.
            // Inspecting open vnode FDs via `PROC_PIDFDVNODEINFO` avoids `proc_listpidspath`'s
            // kernel-wide VM mmap walk (~300ms per call); holding `fd` open keeps this vnode
            // pinned live and readable throughout the scan.
            guard let pids = sameUIDProcessIDs(), pids.contains(pid) else {
                return .competingOrAmbiguous
            }
            var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: 256)
            for otherPID in pids where otherPID > 1 && otherPID != pid {
                if otherProcessMayHoldFlock(pid: otherPID, device: device, inode: inode, descriptors: &descriptors) {
                    return .competingOrAmbiguous
                }
            }
            // Re-check `F_GETLK` after the scan so a competitor that released its lock
            // before its PID was inspected cannot leave a sticky-FHASLOCK target accepted.
            var postLock = flock()
            postLock.l_type = Int16(F_RDLCK)
            postLock.l_whence = Int16(SEEK_SET)
            guard fcntl(fd, F_GETLK, &postLock) == 0, postLock.l_type == F_WRLCK else {
                return .unlocked
            }
            if postLock.l_pid > 0 {
                return postLock.l_pid == pid ? .ownedByTarget : .competingOrAmbiguous
            }
            return .ownedByTarget
        }

        private static func sameUIDProcessIDs() -> [Int32]? {
            let pidStride = MemoryLayout<pid_t>.stride
            let uid = getuid()
            let estimated = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
            guard estimated > 0 else { return nil }
            var slotCount = max(Int(estimated) / pidStride * 2, 1_024)
            while slotCount <= 65_536 {
                var pids = [pid_t](repeating: 0, count: slotCount)
                let capacity = Int32(pids.count * pidStride)
                let bytes = pids.withUnsafeMutableBytes {
                    proc_listpids(UInt32(PROC_UID_ONLY), uid, $0.baseAddress, capacity)
                }
                guard bytes > 0, Int(bytes) % pidStride == 0 else { return nil }
                if bytes < capacity {
                    return Array(pids.prefix(Int(bytes) / pidStride))
                }
                slotCount *= 2
            }
            return nil
        }

        private static func isExitedOrZombie(_ pid: Int32) -> Bool {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            errno = 0
            let readBytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
            if readBytes == size {
                return info.pbi_status == UInt32(SZOMB)
            }
            return errno == ESRCH
        }

        /// Returns `true` if `pid` holds an FD for `(device, inode)` with `FHASLOCK` set,
        /// or if `pid`'s FDs cannot be safely inspected (fail closed).
        private static func otherProcessMayHoldFlock(
            pid: Int32,
            device: UInt32,
            inode: UInt64,
            descriptors: inout [proc_fdinfo]
        ) -> Bool {
            let stride = MemoryLayout<proc_fdinfo>.stride
            var size: Int32 = 0
            while true {
                let capacity = Int32(descriptors.count * stride)
                errno = 0
                size = descriptors.withUnsafeMutableBytes {
                    proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, capacity)
                }
                if size < 0 {
                    return !isExitedOrZombie(pid)
                }
                if size == 0 {
                    // XNU returns 0 both for an empty FD table (errno == 0) and on error/exited PID.
                    return errno != 0 && !isExitedOrZombie(pid)
                }
                guard Int(size) % stride == 0 else {
                    return !isExitedOrZombie(pid)
                }
                if size < capacity {
                    break
                }
                let nextCount = min(descriptors.count * 2, maxFileDescriptors)
                guard nextCount > descriptors.count else {
                    return !isExitedOrZombie(pid)
                }
                descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: nextCount)
            }

            let infoSize = Int32(MemoryLayout<vnode_fdinfo>.size)
            for descriptor in descriptors.prefix(Int(size) / stride) where descriptor.proc_fdtype == PROX_FDTYPE_VNODE {
                var info = vnode_fdinfo()
                errno = 0
                guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEINFO, &info, infoSize) == infoSize else {
                    let code = errno
                    if code == ESRCH {
                        return false
                    }
                    // EPERM is per-vnode DataVault/MAC denial (impossible for the target lock
                    // file already opened above); EBADF/ENOENT mean this FD closed or its vnode
                    // was revoked/unlinked while our pinned lock file remains live.
                    if code == EPERM || code == EBADF || code == ENOENT {
                        continue
                    }
                    return true
                }
                guard
                    info.pvi.vi_stat.vst_dev == device,
                    info.pvi.vi_stat.vst_ino == inode else {
                    continue
                }
                if (info.pfi.fi_openflags & fhaslockFlag) != 0 {
                    return true
                }
            }
            return false
        }

        private static func onlyOwnerCanAccess(_ fd: Int32, owner: uid_t) -> Bool {
            // Darwin returns ENOENT when no extended ACL is attached.
            guard let acl = acl_get_fd(fd) else { return errno == ENOENT }
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            var position = ACL_FIRST_ENTRY
            var entry: acl_entry_t?
            while acl_get_entry(acl, position.rawValue, &entry) == 0 {
                position = ACL_NEXT_ENTRY
                var tag = ACL_UNDEFINED_TAG
                guard let entry, acl_get_tag_type(entry, &tag) == 0 else { return false }
                if tag == ACL_EXTENDED_DENY {
                    continue
                }
                guard tag == ACL_EXTENDED_ALLOW else { return false }
                guard let principal = acl_get_qualifier(entry) else { return false }
                defer { acl_free(principal) }
                var id: id_t = 0
                var type: Int32 = 0
                guard
                    mbr_uuid_to_id(principal.assumingMemoryBound(to: UInt8.self), &id, &type) == 0,
                    type == ID_TYPE_UID,
                    uid_t(id) == owner else {
                    return false
                }
            }
            return true
        }

        public static func processRuntimeID(pid: Int32) -> String? {
            guard pid > 1 else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard
                proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                info.pbi_uid == getuid(),
                info.pbi_start_tvsec > 0 else {
                return nil
            }
            return "\(info.pbi_uid):\(pid):\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
        }
    }
#endif

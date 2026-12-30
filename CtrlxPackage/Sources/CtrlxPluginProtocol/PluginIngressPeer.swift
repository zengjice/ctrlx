import Foundation

/// Captured by the Host from the socket and kernel process table. This type is
/// intentionally not Codable: hook JSON and sidecar output cannot supply it.
public struct PluginIngressPeer: Equatable, Sendable {
    /// Kernel-verified peer chain scoped to the current ingress frame dispatch.
    /// Set exclusively by the Host's `IngressSocketServer` (never decoded from JSON).
    @TaskLocal public static var current: Self?

    /// `true` during read-only permission prechecks (`nativeToolAutoApproval`) ahead
    /// of the ordered ingress stream; plugins must not mutate cached endpoints or
    /// root-session state until the frame runs on the ordered stream.
    @TaskLocal public static var isReadOnlyPrecheck = false

    public struct Process: Equatable, Sendable {
        public let processID: Int32
        public let parentProcessID: Int32
        public let userID: UInt32
        public let startSeconds: UInt64
        public let startMicroseconds: UInt64
        public let sessionID: Int32?
        public let controllingTTY: UInt32?

        public init(
            processID: Int32,
            parentProcessID: Int32,
            userID: UInt32,
            startSeconds: UInt64,
            startMicroseconds: UInt64,
            sessionID: Int32? = nil,
            controllingTTY: UInt32? = nil
        ) {
            self.processID = processID
            self.parentProcessID = parentProcessID
            self.userID = userID
            self.startSeconds = startSeconds
            self.startMicroseconds = startMicroseconds
            self.sessionID = sessionID
            self.controllingTTY = controllingTTY
        }

        public var runtimeID: String {
            "\(userID):\(processID):\(startSeconds):\(startMicroseconds)"
        }

        func wasStarted(after parent: Self) -> Bool {
            startSeconds > parent.startSeconds
                || (startSeconds == parent.startSeconds && startMicroseconds >= parent.startMicroseconds)
        }
    }

    public let processes: [Process]

    private init(processes: [Process]) {
        self.processes = processes
    }

    public func contains(processID: Int32, runtimeID: String) -> Bool {
        processes.contains { $0.processID == processID && $0.runtimeID == runtimeID }
    }

    /// Returns the outermost user-owned ancestor in `processes` sharing the caller's
    /// kernel-verified POSIX session ID and controlling TTY device (e.g. tmux pane shell
    /// or Terminal tab shell). Returns `nil` when headless/non-TTY so unrelated background
    /// or GUI processes cannot share terminal ownership.
    public var controllingTerminalLeader: Process? {
        guard
            let caller = processes.first,
            let tty = caller.controllingTTY,
            tty != 0,
            tty != UInt32(bitPattern: -1),
            let sid = caller.sessionID,
            sid > 1 else {
            return nil
        }
        return processes.last { $0.sessionID == sid && $0.controllingTTY == tty }
    }

    /// Capture while the hook waits for receipt. Recheck the observed chain so
    /// a dead/reparented child or reused PID cannot inherit an old Agent identity.
    public static func capture(
        peerPID: Int32,
        userID: UInt32,
        inspect: (Int32) -> Process?
    ) -> Self? {
        var chain: [Process] = []
        var pid = peerPID
        while pid > 1, chain.count < 64 {
            guard
                let process = inspect(pid), process.processID == pid, process.userID == userID,
                process.startSeconds > 0, !chain.contains(where: { $0.processID == pid }) else { break }
            if let child = chain.last, !child.wasStarted(after: process) {
                return nil
            }
            chain.append(process)
            pid = process.parentProcessID
        }
        guard !chain.isEmpty, chain.allSatisfy({ inspect($0.processID) == $0 }) else { return nil }
        return Self(processes: chain)
    }
}

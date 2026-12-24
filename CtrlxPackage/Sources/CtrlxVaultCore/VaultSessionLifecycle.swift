import CtrlxVaultProtocol
import Darwin
import Dispatch
import Foundation

/// One-shot Unix-domain socket lifecycle channel binding an authorized
/// `CtrlXVault serve-session` proxy strictly to the restarted foreground Agent
/// wrapper (`CtrlXVault exec-session`).
///
/// Why not `#{pane_pid}`:
/// Restarted panes execute `<agent>; exec /bin/sh -c <shell>` so `#{pane_pid}`
/// stays alive as the persistent interactive shell after the Agent exits.
/// Binding to a `FD_CLOEXEC` socket held only by `exec-session` guarantees the
/// proxy tears down immediately (< 200ms) when the Agent exits or fails to
/// start, while the tmux pane returns cleanly to its shell.
public final class VaultSessionLifecycleServer: @unchecked Sendable {
    public let directoryURL: URL
    public let socketPath: String

    private let lock = NSLock()
    private var listenFD: Int32

    public init(baseTemporaryDirectory: URL? = nil) throws {
        let shortID = String(UUID().uuidString.prefix(8)).lowercased()
        let preferredBase = (baseTemporaryDirectory ?? FileManager.default.temporaryDirectory).standardizedFileURL
        var dir = preferredBase.appendingPathComponent("cxv-\(shortID)", isDirectory: true)
        var candidate = dir.appendingPathComponent("s.sock").path
        if candidate.utf8.count >= 100 {
            dir = URL(fileURLWithPath: "/tmp/cxv-\(shortID)", isDirectory: true)
            candidate = dir.appendingPathComponent("s.sock").path
        }

        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            try? FileManager.default.removeItem(at: dir)
            throw VaultError.processFailure("Failed to create session lifecycle socket: \(String(cString: strerror(errno)))")
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(candidate.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            Darwin.close(fd)
            try? FileManager.default.removeItem(at: dir)
            throw VaultError.processFailure("Session lifecycle socket path exceeds AF_UNIX limit: \(candidate)")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for (index, byte) in pathBytes.enumerated() {
                    dst[index] = CChar(bitPattern: byte)
                }
                dst[pathBytes.count] = 0
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, addrLen)
            }
        }
        guard bindResult == 0 else {
            let code = errno
            Darwin.close(fd)
            try? FileManager.default.removeItem(at: dir)
            throw VaultError.processFailure("Failed to bind session lifecycle socket: \(String(cString: strerror(code)))")
        }
        _ = chmod(candidate, 0o600)
        guard Darwin.listen(fd, 1) == 0 else {
            let code = errno
            Darwin.close(fd)
            try? FileManager.default.removeItem(at: dir)
            throw VaultError.processFailure("Failed to listen on session lifecycle socket: \(String(cString: strerror(code)))")
        }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        self.directoryURL = dir
        self.socketPath = candidate
        self.listenFD = fd
    }

    deinit {
        cleanup()
    }

    public func cleanup() {
        let lfd = lock.withLock { () -> Int32 in
            let l = listenFD
            listenFD = -1
            return l
        }
        if lfd >= 0 { Darwin.close(lfd) }
        _ = unlink(socketPath)
        try? FileManager.default.removeItem(at: directoryURL)
    }

    /// Waits for a single same-UID client (`CtrlXVault exec-session`) to attach
    /// AND signal successful target spawn (single byte `'R'`), invokes
    /// `onAttached(true)` once spawned (or `onAttached(false)` if the client
    /// disconnected with EOF before spawning), and resolves immediately when
    /// that client closes the socket (on Agent exit, crash, or failed spawn).
    /// Also exits early on `SIGTERM`/`SIGINT`/`SIGHUP`, Host cancellation via
    /// `stdinFD` EOF before `"attach"`, or `attachTimeout` expiry after `"attach"`.
    public func waitForLifecycleEnd(
        stdinFD: Int32? = nil,
        watchSignals: Bool = true,
        attachTimeout: Duration = .seconds(15),
        onAttached: @escaping @Sendable (_ spawned: Bool) -> Void = { _ in },
        onEnded: (@Sendable () -> Void)? = nil
    ) async {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "com.gravtice.ctrlx.vault.session-lifecycle")
            let state = LifecycleCoordinator()

            let finish: @Sendable () -> Void = { [self] in
                guard let sources = state.finishAndTakeSources() else { return }
                onEnded?()
                for source in sources {
                    source.cancel()
                }
                self.cleanup()
                continuation.resume()
            }

            if watchSignals {
                for sig in [SIGTERM, SIGINT, SIGHUP] {
                    _ = signal(sig, SIG_IGN)
                    let src = DispatchSource.makeSignalSource(signal: sig, queue: queue)
                    src.setEventHandler { finish() }
                    src.resume()
                    state.addSource(src)
                }
            }

            let currentListenFD = lock.withLock { () -> Int32 in
                let fd = listenFD
                listenFD = -1
                return fd
            }
            guard currentListenFD >= 0 else {
                finish()
                return
            }

            let acceptSource = DispatchSource.makeReadSource(fileDescriptor: currentListenFD, queue: queue)
            acceptSource.setCancelHandler {
                Darwin.close(currentListenFD)
            }
            acceptSource.setEventHandler { [self] in
                while true {
                    let accepted = Darwin.accept(currentListenFD, nil, nil)
                    if accepted < 0 {
                        if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                            return
                        }
                        finish()
                        return
                    }
                    _ = fcntl(accepted, F_SETFD, FD_CLOEXEC)
                    var peerUID: uid_t = 0
                    var peerGID: gid_t = 0
                    guard getpeereid(accepted, &peerUID, &peerGID) == 0, peerUID == geteuid() else {
                        Darwin.close(accepted)
                        continue
                    }

                    guard state.markAttached() else {
                        Darwin.close(accepted)
                        return
                    }

                    // Close listener (via acceptSource cancel handler) and unlink
                    // socket path immediately so only this single exec-session can attach.
                    acceptSource.cancel()
                    _ = unlink(self.socketPath)

                    state.cancelPreAttachSources()

                    let clientFlags = fcntl(accepted, F_GETFL, 0)
                    if clientFlags >= 0 {
                        _ = fcntl(accepted, F_SETFL, clientFlags | O_NONBLOCK)
                    }

                    // Only report `attached` (`spawned == true`) AFTER `exec-session`
                    // confirms `posix_spawn` succeeded by writing `spawnReadyByte`.
                    // Premature EOF (0 bytes) reports `spawned == false` so the Host
                    // never mistakes a missing binary for a successful restart.
                    let drainClient: @Sendable () -> Void = {
                        var buffer = [UInt8](repeating: 0, count: 64)
                        while true {
                            let n = Darwin.read(accepted, &buffer, buffer.count)
                            if n > 0 {
                                if buffer[0..<n].contains(VaultSessionLifecycleClient.spawnReadyByte),
                                   state.markSpawnReported() {
                                    onAttached(true)
                                }
                                continue
                            }
                            if n == 0 {
                                if state.markSpawnReported() {
                                    onAttached(false)
                                }
                                finish()
                                return
                            }
                            if errno == EAGAIN || errno == EWOULDBLOCK {
                                return
                            }
                            if errno == EINTR {
                                continue
                            }
                            if state.markSpawnReported() {
                                onAttached(false)
                            }
                            finish()
                            return
                        }
                    }

                    let clientSource = DispatchSource.makeReadSource(fileDescriptor: accepted, queue: queue)
                    clientSource.setCancelHandler {
                        Darwin.close(accepted)
                    }
                    clientSource.setEventHandler {
                        drainClient()
                    }
                    clientSource.resume()
                    state.addSource(clientSource)

                    // Probe once immediately on `queue` in case `'R'` and/or EOF
                    // arrived before `clientSource` armed.
                    drainClient()
                    return
                }
            }
            acceptSource.resume()
            state.addSource(acceptSource)

            let scheduleAttachTimer: @Sendable () -> Void = {
                queue.async {
                    guard !state.isAttachedOrFinished else { return }
                    let timer = DispatchSource.makeTimerSource(queue: queue)
                    let ns = max(1, Int(attachTimeout.components.seconds) * 1_000_000_000 + Int(attachTimeout.components.attoseconds / 1_000_000_000))
                    timer.schedule(deadline: .now() + .nanoseconds(ns))
                    timer.setEventHandler {
                        if !state.isAttachedOrFinished {
                            finish()
                        }
                    }
                    timer.resume()
                    state.addPreAttachSource(timer)
                }
            }

            if let stdinFD {
                DispatchQueue.global(qos: .userInitiated).async {
                    var line = Data()
                    var byte: UInt8 = 0
                    var sawAttachCommand = false
                    while !state.isAttachedOrFinished {
                        let n = Darwin.read(stdinFD, &byte, 1)
                        if n <= 0 {
                            break
                        }
                        if byte == 10 {
                            let text = String(bytes: line, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            line.removeAll(keepingCapacity: true)
                            if text == "attach" {
                                sawAttachCommand = true
                                scheduleAttachTimer()
                                return
                            }
                            if text == "cancel" {
                                if !state.isAttachedOrFinished {
                                    finish()
                                }
                                return
                            }
                        } else if line.count < 128 {
                            line.append(byte)
                        }
                    }
                    if !sawAttachCommand && !state.isAttachedOrFinished {
                        finish()
                    }
                }
            } else {
                scheduleAttachTimer()
            }
        }
    }
}

public enum VaultSessionLifecycleClient {
    /// Single byte written by `exec-session` ONLY inside `onSpawned` once the
    /// target Agent process has actually been launched via `posix_spawn`.
    public static let spawnReadyByte: UInt8 = 0x52 // 'R'

    /// Connects to `socketPath` with `FD_CLOEXEC` set so child processes never
    /// inherit the lifecycle descriptor.
    public static func connect(socketPath: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw VaultError.processFailure("Failed to create session attach socket: \(String(cString: strerror(errno)))")
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            Darwin.close(fd)
            throw VaultError.processFailure("Session attach socket path exceeds AF_UNIX limit.")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for (index, byte) in pathBytes.enumerated() {
                    dst[index] = CChar(bitPattern: byte)
                }
                dst[pathBytes.count] = 0
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        guard connectResult == 0 else {
            let code = errno
            Darwin.close(fd)
            throw VaultError.processFailure("Failed to attach to CtrlXVault proxy session: \(String(cString: strerror(code)))")
        }
        return fd
    }

    /// Attaches to an authorized `CtrlXVault serve-session` proxy and runs the
    /// target Agent in the foreground. Writes `spawnReadyByte` ONLY inside
    /// `onSpawned` once `posix_spawn` succeeds so missing/unexecutable targets
    /// close with 0 bytes (`spawn_failed`), while closing the `FD_CLOEXEC`
    /// socket on exit signals `serve-session` to tear down the proxy immediately.
    public static func runAndWait(
        socketPath: String,
        command: String,
        arguments: [String],
        environment: [String: String],
        onExited: (@Sendable () -> Void)? = nil
    ) async throws -> Int32 {
        let fd = try connect(socketPath: socketPath)
        defer {
            onExited?()
            Darwin.close(fd)
        }
        return try await ForegroundProcessLauncher.runAndWait(
            command: command,
            arguments: arguments,
            environment: environment,
            onSpawned: { _ in
                var ready = spawnReadyByte
                while true {
                    let n = Darwin.write(fd, &ready, 1)
                    if n == 1 { break }
                    if n < 0 && errno == EINTR { continue }
                    break
                }
            }
        )
    }
}

private final class LifecycleCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var attached = false
    private var spawnReported = false
    private var finished = false
    private var sources: [any DispatchSourceProtocol] = []
    private var preAttachSources: [any DispatchSourceProtocol] = []

    var isAttachedOrFinished: Bool {
        lock.withLock { attached || finished }
    }

    func markAttached() -> Bool {
        lock.withLock {
            if finished || attached { return false }
            attached = true
            return true
        }
    }

    func markSpawnReported() -> Bool {
        lock.withLock {
            if spawnReported { return false }
            spawnReported = true
            return true
        }
    }

    func addSource(_ source: any DispatchSourceProtocol) {
        let shouldCancel = lock.withLock { () -> Bool in
            if finished { return true }
            sources.append(source)
            return false
        }
        if shouldCancel { source.cancel() }
    }

    func addPreAttachSource(_ source: any DispatchSourceProtocol) {
        let shouldCancel = lock.withLock { () -> Bool in
            if finished || attached { return true }
            preAttachSources.append(source)
            return false
        }
        if shouldCancel { source.cancel() }
    }

    func cancelPreAttachSources() {
        let toCancel = lock.withLock { () -> [any DispatchSourceProtocol] in
            let taken = preAttachSources
            preAttachSources.removeAll()
            return taken
        }
        for source in toCancel {
            source.cancel()
        }
    }

    func finishAndTakeSources() -> [any DispatchSourceProtocol]? {
        lock.withLock {
            if finished { return nil }
            finished = true
            let taken = sources + preAttachSources
            sources.removeAll()
            preAttachSources.removeAll()
            return taken
        }
    }
}

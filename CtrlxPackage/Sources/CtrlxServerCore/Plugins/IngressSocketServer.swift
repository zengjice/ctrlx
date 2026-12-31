#if os(macOS)
    import ClaudeCodePluginCore
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Darwin
    import Dependencies
    import Foundation
    import Logging

    /// The one app-owned ingress socket (spec §8). A POSIX `AF_UNIX`/`SOCK_STREAM`
    /// accept-loop server (mirrors `APISocketServer`) listening at
    /// `CtrlxPaths.ingressSocketPath`.
    ///
    /// Each connection carries one (or more) length-prefixed frames:
    /// `4-byte big-endian UInt32 length + JSON body`. The server reads a frame,
    /// decodes it (`IngressFrame.decode`), routes by `pluginID` to the owning core's
    /// `handleIngress`, and hands any returned `PluginEvent` to the dispatcher.
    ///
    /// Robustness (spec §8.2/§8.3): frames for disabled/unknown plugins and
    /// malformed frames are dropped with a debug log; the connection survives so a
    /// subsequent good frame still lands.
    public actor IngressSocketServer {
        /// Resolve the enabled core for a `pluginID` (the registry's `core(_:)`).
        public typealias CoreLookup = @Sendable (_ pluginID: String) async -> (any PluginCore)?

        private let logger = Logger(label: "com.jicezeng.ctrlx.ingress-socket")
        private let socketPath: String
        private let coreLookup: CoreLookup
        private let dispatcher: PluginEventDispatcher
        private let timingLog: @Sendable (LogLine) -> Void
        private let onControlIdentityUpdated: @Sendable () async -> Void
        @Dependency(PluginIngressPeerClient.self) private var peerClient

        private typealias PermissionDecision = (reply: UInt8, event: PluginEvent?)

        private enum ReceivedFrame: Sendable {
            case frame(IngressFrame, PluginIngressPeer?, AntigravityHookTiming?, orderedPane: String? = nil)
            case barrier(UUID)
            case nativePermission(PluginIngressPeer?, @Sendable () async -> PermissionDecision)
        }

        private var serverFd: Int32 = -1
        private var isRunning = false
        private var acceptTask: Task<Void, Never>?

        /// The single serial consumer that processes decoded frames in arrival
        /// order, and the continuation per-connection read tasks yield into.
        ///
        /// Hooks carry NO ordering signal (no timestamp/sequence — verified against
        /// the Claude hook spec) and fire as separate connections, so processing one
        /// task per connection let a fast benign frame (e.g. `PostToolUse`) overtake
        /// a slow meaningful one (e.g. `Stop`) and clobber session status. Reads stay
        /// concurrent (no head-of-line blocking), but `handleIngress` + `dispatch`
        /// run one ordinary frame at a time. Only the synchronous Codex permission
        /// decision runs ahead of the FIFO. Its publication keeps its original slot.
        /// A native core may explicitly defer final evidence through
        /// PluginDeferredIngress, retaining this frame's peer
        /// while later frames and ingress barriers keep moving.
        private var consumerTask: Task<Void, Never>?
        private var frameContinuation: AsyncStream<ReceivedFrame>.Continuation?
        private var barriers: [UUID: CheckedContinuation<Void, any Error>] = [:]
        private var nativePermissions: [UUID: CheckedContinuation<UInt8, Never>] = [:]
        private var pendingCodexFrames: [String: Int] = [:]

        /// A hook's ACK only confirms enqueueing. Separate API commands must
        /// wait for those already acknowledged events before reading their state.
        /// A deferred native completion still waits for its final evidence after
        /// this barrier; it cannot publish an unverified terminal state.
        package func waitForPendingFrames() async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    guard !Task.isCancelled, let frames = frameContinuation else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    barriers[id] = continuation
                    frames.yield(.barrier(id))
                }
            } onCancel: {
                Task { await self.cancelBarrier(id) }
            }
        }

        private func cancelBarrier(_ id: UUID) {
            barriers.removeValue(forKey: id)?.resume(throwing: CancellationError())
        }

        /// - Parameters:
        ///   - socketPath: where to bind the ingress socket (typically
        ///     `CtrlxPaths.ingressSocketPath.path`).
        ///   - coreLookup: resolves an enabled core by `pluginID`.
        ///   - dispatcher: receives every `PluginEvent` a core returns.
        public init(
            socketPath: String,
            coreLookup: @escaping CoreLookup,
            dispatcher: PluginEventDispatcher,
            timingLog: @escaping @Sendable (LogLine) -> Void = { _ in },
            onControlIdentityUpdated: @escaping @Sendable () async -> Void = { }
        ) {
            self.socketPath = socketPath
            self.coreLookup = coreLookup
            self.dispatcher = dispatcher
            self.timingLog = timingLog
            self.onControlIdentityUpdated = onControlIdentityUpdated
        }

        /// The path this server binds to (as supplied at init). Exposed so callers
        /// and tests can connect without re-deriving it.
        public var boundSocketPath: String {
            socketPath
        }

        // MARK: - Lifecycle

        /// Bind, listen, and start accepting. Idempotent. If another instance
        /// already owns the socket, this is a no-op (matches `APISocketServer`).
        public func start() throws {
            guard !isRunning else { return }

            if isSocketActive(path: socketPath) {
                logger.info("Another instance already owns the ingress socket, skipping")
                return
            }
            // Ensure the parent directory exists before binding, and lock it to
            // the owning user (0700) so other local users can't reach the socket.
            let dir = (socketPath as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(
                atPath: dir,
                withIntermediateDirectories: true
            )
            chmod(dir, 0o700)
            unlink(socketPath)

            serverFd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard serverFd >= 0 else {
                throw IngressSocketError.socketCreationFailed
            }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            guard socketPath.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
                close(serverFd)
                serverFd = -1
                throw IngressSocketError.pathTooLong
            }
            socketPath.withCString { ptr in
                withUnsafeMutablePointer(to: &addr.sun_path) { sunPath in
                    let raw = UnsafeMutableRawPointer(sunPath)
                    raw.copyMemory(from: ptr, byteCount: socketPath.utf8.count + 1)
                }
            }

            let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    bind(serverFd, sockPtr, addrLen)
                }
            }
            guard bindResult == 0 else {
                close(serverFd)
                serverFd = -1
                throw IngressSocketError.bindFailed
            }

            // Restrict the socket to the owning user: connect() needs write
            // permission on the socket file, so 0600 blocks other local users
            // from injecting frames (which drive keystroke injection + writes).
            chmod(socketPath, 0o600)

            guard listen(serverFd, 16) == 0 else {
                close(serverFd)
                serverFd = -1
                throw IngressSocketError.listenFailed
            }

            isRunning = true
            logger.info("Ingress socket server listening at \(socketPath)")

            // Serial frame consumer: route every decoded frame through one FIFO so
            // status updates are applied in arrival order, not racing
            // processing-completion order.
            let (stream, continuation) = AsyncStream.makeStream(
                of: ReceivedFrame.self,
                bufferingPolicy: .unbounded
            )
            frameContinuation = continuation
            consumerTask = Task {
                for await received in stream {
                    switch received {
                    case let .frame(frame, peer, timing, orderedPane):
                        await AntigravityHookTiming.$current.withValue(timing) {
                            await process(frame, peer: peer, timing: timing)
                        }
                        if !Task.isCancelled, let pane = orderedPane {
                            pendingCodexFrames[pane]? -= 1
                            if pendingCodexFrames[pane] == 0 {
                                pendingCodexFrames[pane] = nil
                            }
                        }
                    case let .nativePermission(peer, decision):
                        let (reply, event) = await decision()
                        if !Task.isCancelled, let event {
                            await dispatcher.publishNativePermission(event, autoApproved: reply == 2, ingressPeer: peer)
                        }
                    case let .barrier(id):
                        barriers.removeValue(forKey: id)?.resume()
                    }
                }
            }

            acceptTask = Task { [weak self] in
                await self?.acceptLoop()
            }
        }

        private func process(_ frame: IngressFrame, peer: PluginIngressPeer?, timing: AntigravityHookTiming?) async {
            timing?.record(.processing)
            guard let core = await coreLookup(frame.pluginID) else {
                timing?.record(.unavailable)
                logger.debug("Dropping ingress frame for unknown/disabled plugin '\(frame.pluginID)'")
                return
            }
            let dispatcher = dispatcher
            let handledDeferred = await PluginIngressPeer.$current.withValue(peer) {
                if let deferred = core as? any PluginDeferredIngress {
                    return await deferred.deferIngress(frame, emit: { event in
                        await AntigravityHookTiming.$current.withValue(timing) {
                            timing?.record(.deferredReady)
                            await dispatcher.dispatch(event, ingressPeer: peer)
                            timing?.record(.dispatched)
                        }
                    })
                }
                return false
            }
            if handledDeferred {
                timing?.record(.deferred)
                return
            }
            if let event = await PluginIngressPeer.$current.withValue(peer, operation: { await core.handleIngress(frame) }) {
                timing?.record(.translated)
                await dispatcher.dispatch(event, ingressPeer: peer)
                if core is any AgentNativeControlIdentityProviding {
                    await onControlIdentityUpdated()
                }
                timing?.record(.dispatched)
            } else {
                if core is any AgentNativeControlIdentityProviding {
                    await onControlIdentityUpdated()
                }
                timing?.record(.ignored)
                logger.debug("Core '\(frame.pluginID)' dropped ingress frame (returned nil)")
            }
        }

        private func receiveCodexFrame(_ frame: IngressFrame, peer: PluginIngressPeer?, receivedAt: Date) async -> UInt8 {
            guard isRunning, let frames = frameContinuation else { return 3 }
            guard frame.context["CTRLX_NATIVE_PERMISSION"] == "1" else {
                // PreToolUse immediately precedes PermissionRequest. It cannot
                // start a conversation or settle an older permission.
                let hook = try? JSONDecoder().decode(CommonHookFields.self, from: frame.payload)
                let orderedPane = hook?.hookEventName == "PreToolUse" ? nil : frame.tmuxPane
                if let pane = orderedPane {
                    pendingCodexFrames[pane, default: 0] += 1
                }
                frames.yield(.frame(frame, peer, nil, orderedPane: orderedPane))
                return 1
            }
            guard let pane = frame.tmuxPane, !pane.isEmpty else { return 3 }
            return await withCheckedContinuation { continuation in
                let id = UUID()
                nativePermissions[id] = continuation
                let decide: @Sendable () async -> PermissionDecision = {
                    await self.processNativePermission(frame, peer: peer, receivedAt: receivedAt, id: id)
                }
                // A preceding hook in this pane can change its conversation. Keep
                // that order, but never wait for another pane's slow publication.
                if pendingCodexFrames[pane] == nil {
                    let decision = Task { await decide() }
                    frames.yield(.nativePermission(peer) { await decision.value })
                } else {
                    frames.yield(.nativePermission(peer, decide))
                }
            }
        }

        private func processNativePermission(_ frame: IngressFrame, peer: PluginIngressPeer?, receivedAt: Date, id: UUID) async -> PermissionDecision {
            var reply: UInt8 = 3
            defer { nativePermissions.removeValue(forKey: id)?.resume(returning: reply) }
            guard
                nativePermissions[id] != nil,
                let request = NativePermissionRequest(frame, peer: peer, receivedAt: receivedAt),
                let core = await coreLookup(frame.pluginID),
                let event = await PluginIngressPeer.$current.withValue(peer, operation: { await core.handleIngress(frame) }),
                event.pluginID == frame.pluginID,
                event.tmuxPane == frame.tmuxPane, nativePermissions[id] != nil else { return (3, nil) }
            logger.info("Native permission received request=\(request.id) receivedAt=\(receivedAt.timeIntervalSince1970)")
            let allowed = await dispatcher.decideNativePermission(event, request: request, ingressPeer: peer)
            if let native = core as? any PluginNativePermissionIngress, let form = event.state?.openForm {
                await native.finishNativePermission(requestID: form.requestID, autoApproved: allowed)
            }
            logger.info("Native permission decision request=\(request.id) allow=\(allowed) elapsedMs=\(Int(Date().timeIntervalSince(receivedAt) * 1_000))")
            reply = allowed ? 2 : 3
            return (reply, event)
        }

        private func nativeToolAutoApproval(_ frame: IngressFrame, peer: PluginIngressPeer?) async -> Bool {
            guard
                frame.pluginID == "antigravity",
                let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                payload["hookEventName"] as? String == "PreToolUse",
                let call = payload["toolCall"] as? [String: Any],
                let id = call["id"] as? String, !id.isEmpty,
                let name = call["name"] as? String, !name.isEmpty, name != "ask_question" else { return false }
            do { try await waitForPendingFrames() }
            catch { return false }
            guard
                let core = await coreLookup(frame.pluginID),
                let event = await PluginIngressPeer.$current.withValue(peer, operation: {
                    await PluginIngressPeer.$isReadOnlyPrecheck.withValue(true) {
                        await core.handleIngress(frame)
                    }
                }),
                event.pluginID == frame.pluginID, event.tmuxPane == frame.tmuxPane,
                event.state == nil, event.notification == nil, event.workflow == nil, event.appActions.isEmpty else { return false }
            return await dispatcher.nativeToolAutoApproval(event, ingressPeer: peer)
        }

        /// Stop accepting, close the socket, and unlink the path. Idempotent.
        public func stop() {
            guard isRunning else { return }
            isRunning = false
            acceptTask?.cancel()
            acceptTask = nil

            // Finishing the stream ends the consumer's `for await`; cancel is a
            // belt-and-suspenders for any in-flight processing.
            frameContinuation?.finish()
            frameContinuation = nil
            consumerTask?.cancel()
            consumerTask = nil
            let pendingPermissions = nativePermissions.values
            nativePermissions.removeAll()
            pendingCodexFrames.removeAll()
            for continuation in pendingPermissions {
                continuation.resume(returning: 3)
            }
            let waiting = barriers.values
            barriers.removeAll()
            for continuation in waiting {
                continuation.resume(throwing: CancellationError())
            }

            if serverFd >= 0 {
                shutdown(serverFd, SHUT_RDWR)
                close(serverFd)
                serverFd = -1
            }
            unlink(socketPath)
            logger.info("Ingress socket server stopped")
        }

        // MARK: - Accept loop

        private func acceptLoop() async {
            acceptLoop: while !Task.isCancelled, isRunning {
                let (clientFd, acceptErrno): (Int32, Int32) = await withCheckedContinuation { continuation in
                    DispatchQueue.global().async { [serverFd] in
                        let fd = accept(serverFd, nil, nil)
                        // Capture errno on the same thread as the failing syscall;
                        // it is thread-local and would be stale once we resume.
                        continuation.resume(returning: (fd, fd < 0 ? errno : 0))
                    }
                }

                guard clientFd >= 0 else {
                    // During shutdown the listening fd is closed out from under
                    // accept(); just exit quietly.
                    guard isRunning else { break }
                    switch acceptErrno {
                    case EINTR,
                         ECONNABORTED,
                         EAGAIN:
                        // A signal interrupted accept(), or the client aborted
                        // between connect() and accept(). Recoverable — retry.
                        continue
                    case EMFILE,
                         ENFILE,
                         ENOBUFS,
                         ENOMEM:
                        // Resource pressure (fd / memory limit). Back off briefly
                        // so we don't busy-spin, then keep serving — ingress must
                        // survive a transient spike rather than die for the rest of
                        // the app's lifetime.
                        logger.error("Ingress accept() hit a resource limit (errno \(acceptErrno)); backing off")
                        try? await Task.sleep(for: .milliseconds(100))
                        continue
                    default:
                        // Genuinely fatal (e.g. the listening socket is gone).
                        logger.error("Ingress accept() failed fatally (errno \(acceptErrno)); stopping ingress server")
                        break acceptLoop
                    }
                }

                // Bound each blocking read so a stalled client (e.g. a large
                // length prefix then silence) can't park a thread + fd
                // indefinitely; the read completes on the timeout instead. The
                // bridge writes its frame immediately, so 30s is far more than any
                // real client needs.
                var readTimeout = timeval(tv_sec: 30, tv_usec: 0)
                setsockopt(
                    clientFd, SOL_SOCKET, SO_RCVTIMEO,
                    &readTimeout, socklen_t(MemoryLayout<timeval>.size)
                )

                guard let continuation = frameContinuation else {
                    close(clientFd)
                    continue
                }

                // Each connection's frames are READ in their own task so a slow or
                // stalled client (one that connects but holds the socket open) can't
                // head-of-line-block others, but the decoded frames are yielded into
                // the serial consumer above, which processes them one at a time. For
                // ordering across connections the ingress relies on agent hooks being
                // synchronous (one connection at a time — Claude/Codex wait for each
                // hook process to exit before firing the next), so a same-session
                // frame can't race a later one; frames from different sessions don't
                // need a relative order. The bridge writes one frame and disconnects.
                let logger = logger
                let peerClient = peerClient
                let timingLog = timingLog
                Task { [weak self] in
                    await Self.readFrames(clientFd, into: continuation, peerClient: peerClient, logger: logger, timingLog: timingLog, codexIngress: { [weak self] frame, peer, receivedAt in
                        await self?.receiveCodexFrame(frame, peer: peer, receivedAt: receivedAt) ?? 3
                    }) { [weak self] frame, peer in
                        await self?.nativeToolAutoApproval(frame, peer: peer) ?? false
                    }
                }
            }
        }

        /// Read length-prefixed frames from one client until it disconnects (spec
        /// §8) and yield each decoded frame into the serial consumer. Malformed
        /// frames are dropped with a debug log; the connection survives for the next
        /// frame. Routing (`coreLookup` + `handleIngress` + `dispatch`) happens in
        /// the consumer so frames are processed one at a time in arrival order.
        private static func readFrames(
            _ fd: Int32,
            into continuation: AsyncStream<ReceivedFrame>.Continuation,
            peerClient: PluginIngressPeerClient,
            logger: Logger,
            timingLog: @escaping @Sendable (LogLine) -> Void,
            codexIngress: @escaping @Sendable (IngressFrame, PluginIngressPeer?, Date) async -> UInt8,
            nativeToolAutoApproval: @escaping @Sendable (IngressFrame, PluginIngressPeer?) async -> Bool
        ) async {
            defer { close(fd) }

            while true {
                // 1) Read the 4-byte big-endian length prefix.
                guard let lengthData = await readExactly(fd, count: 4), lengthData.count == 4 else {
                    break // clean disconnect or short read → done with this client
                }
                let bodyLength = lengthData.withUnsafeBytes { raw in
                    UInt32(bigEndian: raw.loadUnaligned(as: UInt32.self))
                }

                // Guard against an absurd length (protects against a hostile or
                // corrupt prefix). 16 MB is far beyond any real hook payload.
                guard bodyLength > 0, bodyLength <= 16 * 1_024 * 1_024 else {
                    logger.debug("Ingress frame length \(bodyLength) out of range, dropping connection")
                    break
                }

                // 2) Read exactly `bodyLength` body bytes.
                guard
                    let body = await readExactly(fd, count: Int(bodyLength)),
                    body.count == Int(bodyLength)
                else {
                    break // truncated body → give up on this client
                }

                // 3) Decode + hand off. A malformed frame is dropped but the socket
                // survives for the next frame.
                let frame: IngressFrame
                let received = ContinuousClock.now
                let receivedAt = Date()
                do {
                    frame = try IngressFrame.decode(body: body)
                } catch {
                    logger.debug("Dropping malformed ingress frame: \(error)")
                    continue
                }

                let timing = AntigravityHookTiming(frame: frame, received: received, receivedAt: receivedAt, log: timingLog)
                timing?.record(.received)
                let peer = peerClient.capture(fd)
                timing?.record(.enqueued)
                let codexPermission = frame.pluginID == "codex" && frame.context["CTRLX_NATIVE_PERMISSION"] == "1"
                let reply: UInt8
                if frame.pluginID == "codex" {
                    reply = await codexIngress(frame, peer, receivedAt)
                } else if frame.context["CTRLX_NATIVE_TOOL_PERMISSION"] == "1" {
                    timing?.record(.processing)
                    reply = await nativeToolAutoApproval(frame, peer) ? 2 : 1
                    continuation.yield(.frame(frame, peer, timing))
                    timing?.record(.dispatched)
                } else {
                    reply = 1
                    continuation.yield(.frame(frame, peer, timing))
                }
                if codexPermission || frame.context["CTRLX_INGRESS_ACK"] == "1" {
                    // 1 is receipt, 2 is a verified native allow, 3 is fallthrough.
                    // The bridge waits here so kernel ancestry remains available
                    // until captured, even when event processing is queued.
                    var noSIGPIPE: Int32 = 1
                    guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout.size(ofValue: noSIGPIPE))) == 0 else { break }
                    var acknowledgement = reply
                    guard Darwin.write(fd, &acknowledgement, 1) == 1 else {
                        if codexPermission {
                            logger.warning("Native permission reply failed request=\(UUID(uuidString: frame.context["CTRLX_PERMISSION_REQUEST_ID"] ?? "")?.uuidString ?? "invalid")")
                        }
                        break
                    }
                    if codexPermission {
                        logger.info("Native permission replied request=\(UUID(uuidString: frame.context["CTRLX_PERMISSION_REQUEST_ID"] ?? "")?.uuidString ?? "invalid") decision=\(reply)")
                    }
                }
            }
        }

        /// Read exactly `count` bytes from `fd`, or `nil` if the peer closed before
        /// `count` bytes arrived. Runs the blocking reads off the cooperative pool.
        private static func readExactly(_ fd: Int32, count: Int) async -> Data? {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    var buffer = Data()
                    buffer.reserveCapacity(count)
                    var scratch = [UInt8](repeating: 0, count: min(count, 4_096))
                    while buffer.count < count {
                        let remaining = count - buffer.count
                        let toRead = min(remaining, scratch.count)
                        let n = scratch.withUnsafeMutableBytes { ptr in
                            Darwin.read(fd, ptr.baseAddress, toRead)
                        }
                        if n > 0 {
                            buffer.append(contentsOf: scratch[0..<n])
                        } else {
                            // n == 0 → EOF; n < 0 → error. Either way, stop.
                            continuation.resume(returning: buffer.isEmpty ? nil : buffer)
                            return
                        }
                    }
                    continuation.resume(returning: buffer)
                }
            }
        }

        // MARK: - Socket liveness probe

        private func isSocketActive(path: String) -> Bool {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { close(fd) }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
            path.withCString { ptr in
                withUnsafeMutablePointer(to: &addr.sun_path) { sunPath in
                    let raw = UnsafeMutableRawPointer(sunPath)
                    raw.copyMemory(from: ptr, byteCount: path.utf8.count + 1)
                }
            }

            let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let connected = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    connect(fd, sockPtr, addrLen)
                }
            }
            return connected == 0
        }
    }

    // MARK: - Errors

    package enum IngressSocketError: Error, LocalizedError {
        case socketCreationFailed
        case bindFailed
        case listenFailed
        case pathTooLong

        package var errorDescription: String? {
            switch self {
            case .socketCreationFailed: "Failed to create the ingress Unix domain socket"
            case .bindFailed: "Failed to bind the ingress socket"
            case .listenFailed: "Failed to listen on the ingress socket"
            case .pathTooLong: "Ingress socket path exceeds the maximum length"
            }
        }
    }
#endif

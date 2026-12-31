#if canImport(Network)
    import Foundation
    import Network
    import Synchronization

    public enum LoopbackWebSocketOpcode: Sendable {
        case text
        case binary
    }

    public enum LoopbackWebSocketError: Error, Sendable {
        case closed
        case listenerFailed(String)
        case noPort
    }

    /// Lightweight `Network.framework` WebSocket connection for loopback unit tests
    /// without depending on Vapor or SwiftNIO. Preserves reference identity (`===`),
    /// strict per-connection FIFO frame delivery, and single-shot close notification.
    public final class LoopbackWebSocket: @unchecked Sendable {
        private let connection: NWConnection
        private let queue: DispatchQueue
        private let lock = NSLock()
        private var closed = false
        private var textHandler: (@Sendable (LoopbackWebSocket, String) -> Void)?
        private var binaryHandler: (@Sendable (LoopbackWebSocket, Data) -> Void)?
        private var closeHandler: (@Sendable (LoopbackWebSocket) -> Void)?

        init(connection: NWConnection, queue: DispatchQueue) {
            self.connection = connection
            self.queue = queue
        }

        public var isClosed: Bool {
            lock.withLock { closed }
        }

        public func onText(_ handler: @escaping @Sendable (LoopbackWebSocket, String) -> Void) {
            lock.withLock { textHandler = handler }
        }

        public func onBinary(_ handler: @escaping @Sendable (LoopbackWebSocket, Data) -> Void) {
            lock.withLock { binaryHandler = handler }
        }

        public func onClose(_ handler: @escaping @Sendable (LoopbackWebSocket) -> Void) {
            let alreadyClosed = lock.withLock { () -> Bool in
                if closed {
                    return true
                }
                closeHandler = handler
                return false
            }
            if alreadyClosed {
                handler(self)
            }
        }

        public func send(raw data: Data, opcode: LoopbackWebSocketOpcode) async throws {
            guard !isClosed else {
                throw LoopbackWebSocketError.closed
            }
            let wsOpcode: NWProtocolWebSocket.Opcode = switch opcode {
            case .text: .text
            case .binary: .binary
            }
            let metadata = NWProtocolWebSocket.Metadata(opcode: wsOpcode)
            let context = NWConnection.ContentContext(identifier: "loopback-ws-frame", metadata: [metadata])
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(
                    content: data,
                    contentContext: context,
                    isComplete: true,
                    completion: .contentProcessed { error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    }
                )
            }
        }

        public func send(_ text: String) {
            guard !isClosed else { return }
            let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
            let context = NWConnection.ContentContext(identifier: "loopback-ws-text", metadata: [metadata])
            connection.send(content: Data(text.utf8), contentContext: context, isComplete: true, completion: .idempotent)
        }

        public func close() {
            markClosedAndNotify()
            connection.cancel()
        }

        func startReceiving() {
            receiveNext()
        }

        func markClosedAndNotify() {
            let handler: (@Sendable (LoopbackWebSocket) -> Void)? = lock.withLock {
                guard !closed else { return nil }
                closed = true
                let current = closeHandler
                closeHandler = nil
                textHandler = nil
                binaryHandler = nil
                return current
            }
            handler?(self)
        }

        private func receiveNext() {
            guard !isClosed else { return }
            connection.receiveMessage { [weak self] data, context, isComplete, error in
                guard let self else { return }
                let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                    as? NWProtocolWebSocket.Metadata
                if let metadata {
                    switch metadata.opcode {
                    case .text:
                        let payload = data ?? Data()
                        let handler = self.lock.withLock { self.textHandler }
                        handler?(self, String(bytes: payload, encoding: .utf8) ?? "")
                    case .binary:
                        let handler = self.lock.withLock { self.binaryHandler }
                        handler?(self, data ?? Data())
                    case .close:
                        self.markClosedAndNotify()
                        self.connection.cancel()
                        return
                    case .ping,
                         .pong,
                         .cont:
                        break
                    @unknown default:
                        break
                    }
                } else if let data, !data.isEmpty {
                    let handler = self.lock.withLock { self.binaryHandler }
                    handler?(self, data)
                } else if isComplete && data == nil && error == nil {
                    self.markClosedAndNotify()
                    self.connection.cancel()
                    return
                }
                if error != nil {
                    self.markClosedAndNotify()
                    self.connection.cancel()
                    return
                }
                self.receiveNext()
            }
        }
    }

    /// Ephemeral localhost RFC 6455 WebSocket server backed by `Network.framework`.
    /// Replaces Vapor `Application.make(.testing)` in non-Relay unit tests.
    ///
    /// Note: `NWProtocolWebSocket` does not expose the HTTP upgrade request path
    /// (`nw_ws_request_t` exposes only subprotocols and additional headers), so
    /// this loopback double is path-agnostic; `/api/ws` route matching and
    /// wrong-path rejection are covered by the real Vapor Relay integration
    /// tests in `CtrlxExternalServerTests`.
    public final class LoopbackWebSocketServer: @unchecked Sendable {
        public let port: Int
        private let listener: NWListener
        private let queue: DispatchQueue
        private let lock = NSLock()
        private var stopped = false
        private var sockets: [ObjectIdentifier: LoopbackWebSocket] = [:]

        private init(listener: NWListener, port: Int, queue: DispatchQueue) {
            self.listener = listener
            self.port = port
            self.queue = queue
        }

        public static func start(
            maxFrameSize: Int = 16 * 1024 * 1024,
            autoReplyPing: Bool = true,
            onConnect: @escaping @Sendable (LoopbackWebSocket) -> Void
        ) async throws -> LoopbackWebSocketServer {
            let queue = DispatchQueue(label: "com.ctrlx.test.loopback-ws.\(UUID().uuidString)")
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.enableKeepalive = false
            let wsOptions = NWProtocolWebSocket.Options()
            wsOptions.autoReplyPing = autoReplyPing
            wsOptions.maximumMessageSize = max(maxFrameSize, 64 * 1024)

            let parameters = NWParameters(tls: nil, tcp: tcpOptions)
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

            let listener = try NWListener(using: parameters)
            let serverBox = ServerBox()

            listener.newConnectionHandler = { connection in
                guard let server = serverBox.server, !server.isStopped else {
                    connection.cancel()
                    return
                }
                let connQueue = DispatchQueue(label: "com.ctrlx.test.loopback-ws.conn.\(UUID().uuidString)")
                let socket = LoopbackWebSocket(connection: connection, queue: connQueue)
                server.register(socket)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        guard !server.isStopped else {
                            socket.close()
                            return
                        }
                        onConnect(socket)
                        socket.startReceiving()
                    case .failed,
                         .cancelled:
                        server.unregister(socket)
                        socket.markClosedAndNotify()
                    default:
                        break
                    }
                }
                connection.start(queue: connQueue)
            }

            let port: Int = try await withCheckedThrowingContinuation { continuation in
                let resumed = Mutex(false)
                let claimOnce: @Sendable () -> Bool = {
                    resumed.withLock { flag in
                        guard !flag else { return false }
                        flag = true
                        return true
                    }
                }
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        let resolvedPort = listener.port.map { Int($0.rawValue) }
                        guard claimOnce() else { return }
                        if let resolvedPort, resolvedPort > 0 {
                            continuation.resume(returning: resolvedPort)
                        } else {
                            listener.cancel()
                            continuation.resume(throwing: LoopbackWebSocketError.noPort)
                        }
                    case let .failed(error):
                        let shouldResume = claimOnce()
                        listener.cancel()
                        if shouldResume {
                            continuation.resume(throwing: LoopbackWebSocketError.listenerFailed(error.localizedDescription))
                        }
                    case .cancelled:
                        if claimOnce() {
                            continuation.resume(throwing: LoopbackWebSocketError.closed)
                        }
                    default:
                        break
                    }
                }
                listener.start(queue: queue)
            }

            let server = LoopbackWebSocketServer(listener: listener, port: port, queue: queue)
            serverBox.server = server
            return server
        }

        public func stop() {
            let activeSockets: [LoopbackWebSocket] = lock.withLock {
                guard !stopped else { return [] }
                stopped = true
                let all = Array(sockets.values)
                sockets.removeAll()
                return all
            }
            listener.cancel()
            for socket in activeSockets {
                socket.close()
            }
        }

        public func shutdown() async {
            stop()
        }

        private var isStopped: Bool {
            lock.withLock { stopped }
        }

        private func register(_ socket: LoopbackWebSocket) {
            let shouldClose = lock.withLock { () -> Bool in
                if stopped {
                    return true
                }
                sockets[ObjectIdentifier(socket)] = socket
                return false
            }
            if shouldClose {
                socket.close()
            }
        }

        private func unregister(_ socket: LoopbackWebSocket) {
            _ = lock.withLock {
                sockets.removeValue(forKey: ObjectIdentifier(socket))
            }
        }

        final private class ServerBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: LoopbackWebSocketServer?

            var server: LoopbackWebSocketServer? {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
    }
#endif

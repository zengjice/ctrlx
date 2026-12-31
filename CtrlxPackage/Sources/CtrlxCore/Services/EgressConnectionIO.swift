import Foundation

#if canImport(Network)
    import Network
#endif

/// Thread-safe one-shot latch for bridging callback-based Network.framework APIs
/// into Swift Concurrency without risking double continuation resumes.
final public class EgressOneShotFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var set = false

    public init() { }

    public func trySet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !set else { return false }
        set = true
        return true
    }
}

/// Constant-time byte comparison for local proxy credentials.
public enum EgressSecurityHelpers {
    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        constantTimeEqual(Data(lhs.utf8), Data(rhs.utf8))
    }

    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        let a = Array(lhs)
        let b = Array(rhs)
        let maxLen = max(a.count, b.count)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        for i in 0..<maxLen {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            diff |= (x ^ y)
        }
        return diff == 0
    }
}

#if canImport(Network)
    public enum EgressConnectionError: Error, LocalizedError, Sendable {
        case failed(String)
        case cancelled
        case timedOut
        case unexpectedEOF
        case headerTooLarge
        case protocolViolation(String)

        public var errorDescription: String? {
            switch self {
            case let .failed(reason): reason
            case .cancelled: "Connection cancelled."
            case .timedOut: "Connection timed out."
            case .unexpectedEOF: "Connection closed unexpectedly."
            case .headerTooLarge: "Proxy header exceeded maximum allowed size."
            case let .protocolViolation(reason): reason
            }
        }
    }

    public struct EgressReadResult: Sendable {
        public let data: Data
        public let isEOF: Bool

        public init(data: Data, isEOF: Bool) {
            self.data = data
            self.isEOF = isEOF
        }
    }

    /// Reusable Swift Concurrency helpers over `Network.framework` `NWConnection`.
    public enum EgressConnectionIO {
        /// TCP parameters with OS-level keepalive enabled so silently dropped half-open
        /// connections (without FIN/RST) are reaped automatically without disrupting
        /// quiet long-lived SSE/gRPC streams.
        public static func makeTCPParameters(allowLocalEndpointReuse: Bool = false) -> NWParameters {
            let tcp = NWProtocolTCP.Options()
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 60
            tcp.keepaliveInterval = 15
            tcp.keepaliveCount = 4
            let params = NWParameters(tls: nil, tcp: tcp)
            if allowLocalEndpointReuse {
                params.allowLocalEndpointReuse = true
            }
            return params
        }

        /// Installs a continuous terminal-failure observer on an established `NWConnection`.
        /// Fires `onFailure` at most once if the connection transitions to `.failed(_)`
        /// (including OS TCP keepalive timeouts while parked in `waitForReadWindow` without
        /// active read/write I/O). Call `clearTerminalFailureObserver(on:)` before intentional
        /// local cancellation or graceful EOF drain (Review #2).
        public static func watchTerminalFailure(
            on connection: NWConnection,
            onFailure: @escaping @Sendable () -> Void
        ) {
            let fired = EgressOneShotFlag()
            connection.stateUpdateHandler = { state in
                if case .failed = state {
                    guard fired.trySet() else { return }
                    connection.stateUpdateHandler = nil
                    onFailure()
                }
            }
            if case .failed = connection.state {
                guard fired.trySet() else { return }
                connection.stateUpdateHandler = nil
                onFailure()
            }
        }

        /// Clears any installed terminal-failure observer before intentional close or EOF drain.
        public static func clearTerminalFailureObserver(on connection: NWConnection) {
            connection.stateUpdateHandler = nil
        }

        /// Returns `true` if `connection` has already entered a terminal `.failed` or `.cancelled` state.
        public static func isTerminated(_ connection: NWConnection) -> Bool {
            switch connection.state {
            case .failed,
                 .cancelled:
                true
            default:
                false
            }
        }

        /// Installs a one-shot observer for terminal `.failed` or `.cancelled` transitions on
        /// `connection` without issuing an extra `receive()` call. Used during pre-active
        /// admission waits so peer TCP RST immediately releases reserved drain slots (Review #3①-B).
        public static func watchTermination(
            on connection: NWConnection,
            onTerminated: @escaping @Sendable () -> Void
        ) {
            let fired = EgressOneShotFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .failed,
                     .cancelled:
                    guard fired.trySet() else { return }
                    connection.stateUpdateHandler = nil
                    onTerminated()
                default:
                    break
                }
            }
            if isTerminated(connection) {
                guard fired.trySet() else { return }
                connection.stateUpdateHandler = nil
                onTerminated()
            }
        }

        /// Starts `connection` on `queue` and awaits `.ready` with bounded timeout and
        /// fail-fast handling for terminal `.waiting` errors (e.g. `ECONNREFUSED`).
        public static func start(
            _ connection: NWConnection,
            queue: DispatchQueue,
            timeoutSeconds: TimeInterval = 15
        ) async throws {
            let timeoutTask = Task {
                try await Task.sleep(for: .seconds(timeoutSeconds))
                connection.cancel()
            }
            defer { timeoutTask.cancel() }

            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let done = EgressOneShotFlag()
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            guard done.trySet() else { return }
                            connection.stateUpdateHandler = nil
                            continuation.resume(returning: ())
                        case let .failed(error):
                            guard done.trySet() else { return }
                            connection.stateUpdateHandler = nil
                            continuation.resume(throwing: EgressConnectionError.failed(error.localizedDescription))
                        case let .waiting(error):
                            if Self.isTerminalWaitingError(error) {
                                guard done.trySet() else { return }
                                connection.stateUpdateHandler = nil
                                connection.cancel()
                                continuation.resume(throwing: EgressConnectionError.failed(error.localizedDescription))
                            }
                        case .cancelled:
                            guard done.trySet() else { return }
                            connection.stateUpdateHandler = nil
                            if timeoutTask.isCancelled {
                                continuation.resume(throwing: EgressConnectionError.cancelled)
                            } else {
                                continuation.resume(throwing: EgressConnectionError.timedOut)
                            }
                        default:
                            break
                        }
                    }
                    connection.start(queue: queue)
                }
            } onCancel: {
                connection.cancel()
            }
        }

        final private class ReceiveCancellationState: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<EgressReadResult, Error>?
            private var cancelled = false
            private var finished = false

            package func install(_ continuation: CheckedContinuation<EgressReadResult, Error>) -> Bool {
                let alreadyCancelled: Bool = lock.withLock {
                    if cancelled {
                        finished = true
                        return true
                    }
                    self.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(throwing: EgressConnectionError.cancelled)
                    return false
                }
                return true
            }

            package func complete(_ result: Result<EgressReadResult, Error>) {
                let pending: CheckedContinuation<EgressReadResult, Error>? = lock.withLock {
                    guard !finished else { return nil }
                    finished = true
                    let current = continuation
                    continuation = nil
                    return current
                }
                pending?.resume(with: result)
            }

            package func cancel() {
                let pending: CheckedContinuation<EgressReadResult, Error>? = lock.withLock {
                    cancelled = true
                    guard !finished else { return nil }
                    finished = true
                    let current = continuation
                    continuation = nil
                    return current
                }
                pending?.resume(throwing: EgressConnectionError.cancelled)
            }
        }

        /// Reads up to `maxLength` bytes from `connection`.
        ///
        /// Task cancellation resumes the caller with `EgressConnectionError.cancelled` WITHOUT
        /// calling `connection.cancel()`, so graceful EOF write draining can finish writing queued
        /// tail bytes on the same `NWConnection` before the owner closes the socket (Review #3).
        /// Abortive paths (`teardown`, reset, handshake timeout) cancel `connection` explicitly.
        public static func receiveChunk(
            from connection: NWConnection,
            minLength: Int = 1,
            maxLength: Int
        ) async throws -> EgressReadResult {
            let state = ReceiveCancellationState()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<EgressReadResult, Error>) in
                    guard state.install(continuation) else { return }
                    connection.receive(minimumIncompleteLength: max(1, minLength), maximumLength: max(1, maxLength)) { content, _, isComplete, error in
                        if let error {
                            state.complete(.failure(EgressConnectionError.failed(error.localizedDescription)))
                            return
                        }
                        let bytes = content ?? Data()
                        state.complete(.success(EgressReadResult(data: bytes, isEOF: isComplete)))
                    }
                }
            } onCancel: {
                state.cancel()
            }
        }

        public static func sendAll(_ data: Data, on connection: NWConnection) async throws {
            guard !data.isEmpty else { return }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let done = EgressOneShotFlag()
                    connection.send(content: data, completion: .contentProcessed { error in
                        guard done.trySet() else { return }
                        if let error {
                            continuation.resume(throwing: EgressConnectionError.failed(error.localizedDescription))
                        } else {
                            continuation.resume(returning: ())
                        }
                    })
                }
            } onCancel: {
                connection.cancel()
            }
        }

        /// Sends a graceful TCP FIN (`isComplete: true`) with a bounded timeout so the peer
        /// observes clean EOF after all prior `sendAll` bytes have been delivered.
        public static func sendEOF(on connection: NWConnection, timeoutSeconds: TimeInterval = 1) async {
            let timeoutTask = Task {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                connection.cancel()
            }
            defer { timeoutTask.cancel() }

            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let done = EgressOneShotFlag()
                    connection.send(
                        content: nil,
                        contentContext: .finalMessage,
                        isComplete: true,
                        completion: .contentProcessed { _ in
                            guard done.trySet() else { return }
                            continuation.resume()
                        }
                    )
                }
            } onCancel: {
                connection.cancel()
            }
        }

        /// Reads until `buffer` contains at least `count` bytes, returning and consuming `count` bytes.
        public static func readExact(
            count: Int,
            from connection: NWConnection,
            buffer: inout Data,
            maxChunk: Int = 4_096
        ) async throws -> Data {
            guard count > 0 else { return Data() }
            while buffer.count < count {
                let result = try await receiveChunk(from: connection, minLength: 1, maxLength: max(maxChunk, count - buffer.count))
                if !result.data.isEmpty {
                    buffer.append(result.data)
                }
                if buffer.count >= count {
                    break
                }
                if result.isEOF {
                    throw EgressConnectionError.unexpectedEOF
                }
            }
            let out = Data(buffer.prefix(count))
            buffer.removeFirst(count)
            return out
        }

        /// Reads an HTTP header block terminated by `\r\n\r\n`, returning header bytes (including delimiter)
        /// and leaving any trailing bytes in `buffer`.
        public static func readHTTPHeaderBlock(
            from connection: NWConnection,
            buffer: inout Data,
            maxBytes: Int
        ) async throws -> Data {
            let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
            while true {
                if let range = buffer.range(of: delimiter) {
                    let headerEnd = range.upperBound
                    if headerEnd > maxBytes {
                        throw EgressConnectionError.headerTooLarge
                    }
                    let header = Data(buffer[..<headerEnd])
                    buffer.removeFirst(headerEnd)
                    return header
                }
                if buffer.count >= maxBytes {
                    throw EgressConnectionError.headerTooLarge
                }
                let remaining = maxBytes - buffer.count
                let result = try await receiveChunk(from: connection, minLength: 1, maxLength: min(4_096, remaining))
                if !result.data.isEmpty {
                    buffer.append(result.data)
                }
                if let range = buffer.range(of: delimiter) {
                    let headerEnd = range.upperBound
                    let header = Data(buffer[..<headerEnd])
                    buffer.removeFirst(headerEnd)
                    return header
                }
                if result.isEOF {
                    throw EgressConnectionError.unexpectedEOF
                }
            }
        }

        private static func isTerminalWaitingError(_ error: NWError) -> Bool {
            switch error {
            case let .posix(code):
                switch code {
                case .ECONNREFUSED,
                     .EHOSTUNREACH,
                     .ENETUNREACH,
                     .EACCES,
                     .EPERM,
                     .EINVAL,
                     .EADDRNOTAVAIL:
                    true
                default:
                    false
                }
            case .dns:
                true
            default:
                false
            }
        }
    }
#endif

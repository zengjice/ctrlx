import CtrlxVaultProtocol
import Darwin
import Foundation
import Network
import Security

/// Short-lived loopback HTTP/SSE/WebSocket placeholder-swapping proxy owned by
/// `CtrlXVault.app`. Binds strictly to `127.0.0.1:0`, authenticates every
/// request against a 256-bit per-session placeholder in constant time, swaps
/// only the configured auth header to the real secret, blocks path traversal
/// and cross-origin 3xx redirects, never logs bodies or headers, and tears down
/// all sockets + zeroes secret memory immediately on `stop()`.
public actor EphemeralSecretProxy {
    public struct Configuration: Sendable {
        public let allowedBaseURL: String
        public let authHeader: VaultAuthHeader
        /// Allows `http://127.0.0.1` / `http://localhost` upstream strictly for
        /// offline unit tests with a local mock server. Production code leaves
        /// this `false`, enforcing `https://`.
        public let allowLoopbackHTTPForTesting: Bool

        public init(
            allowedBaseURL: String,
            authHeader: VaultAuthHeader,
            allowLoopbackHTTPForTesting: Bool = false
        ) {
            self.allowedBaseURL = allowedBaseURL
            self.authHeader = authHeader
            self.allowLoopbackHTTPForTesting = allowLoopbackHTTPForTesting
        }
    }

    private struct UpstreamTarget: Sendable {
        let scheme: String
        let host: String
        let port: UInt16
        let basePath: String
        let hostHeaderValue: String
        let useTLS: Bool

        var originKey: String {
            "\(scheme)://\(host):\(port)"
        }
    }

    public nonisolated let placeholderToken: String
    private let authHeader: VaultAuthHeader
    private let upstream: UpstreamTarget
    private let networkQueue = DispatchQueue(label: "com.gravtice.ctrlx.vault.proxy", qos: .userInitiated)

    private var secretBytes: [UInt8]
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var stopped = false
    public private(set) var port: UInt16 = 0

    public var localBaseURL: String {
        "http://127.0.0.1:\(port)"
    }

    public init(configuration: Configuration, secret: String) throws {
        guard !secret.isEmpty else {
            throw VaultError.proxyFailure("Secret must not be empty.")
        }
        let normalized = try VaultLaunchSpec.normalizedBaseURLString(
            configuration.allowedBaseURL,
            allowLoopbackHTTP: configuration.allowLoopbackHTTPForTesting
        )
        guard
            let components = URLComponents(string: normalized),
            let scheme = components.scheme?.lowercased(),
            let host = components.host?.lowercased(), !host.isEmpty else {
            throw VaultError.invalidURL("Invalid upstream URL '\(configuration.allowedBaseURL)'.")
        }
        let useTLS = scheme == "https"
        let resolvedPort = UInt16(components.port ?? (useTLS ? 443 : 80))
        let isDefaultPort = (useTLS && resolvedPort == 443) || (!useTLS && resolvedPort == 80)
        let hostHeader = isDefaultPort ? host : "\(host):\(resolvedPort)"

        self.upstream = UpstreamTarget(
            scheme: scheme,
            host: host,
            port: resolvedPort,
            basePath: components.percentEncodedPath,
            hostHeaderValue: hostHeader,
            useTLS: useTLS
        )
        self.authHeader = configuration.authHeader
        self.secretBytes = Array(secret.utf8)
        self.placeholderToken = try Self.generatePlaceholderToken()
    }

    public func start() async throws -> UInt16 {
        guard !stopped else {
            throw VaultError.proxyFailure("Proxy was already stopped.")
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

        let nwListener = try NWListener(using: params)
        self.listener = nwListener

        let readyPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = LockedFlag()
            nwListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard resumed.trySet() else { return }
                    if let rawPort = nwListener.port?.rawValue, rawPort > 0 {
                        continuation.resume(returning: rawPort)
                    } else {
                        continuation.resume(throwing: VaultError.proxyFailure("Loopback listener bound to port 0."))
                    }
                case let .failed(error):
                    guard resumed.trySet() else { return }
                    continuation.resume(throwing: VaultError.proxyFailure("Loopback listener failed: \(error.localizedDescription)"))
                case .cancelled:
                    guard resumed.trySet() else { return }
                    continuation.resume(throwing: VaultError.proxyFailure("Loopback listener cancelled before ready."))
                default:
                    break
                }
            }
            nwListener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                Task {
                    await self.handleClientConnection(connection)
                }
            }
            nwListener.start(queue: networkQueue)
        }

        self.port = readyPort
        return readyPort
    }

    /// Cancels the listener and every active connection immediately, and zeroes
    /// the in-memory secret bytes via `memset_s`.
    public func stop() {
        guard !stopped else { return }
        stopped = true
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        for connection in activeConnections.values {
            connection.cancel()
        }
        activeConnections.removeAll()
        zeroSecretBytes()
    }

    private func zeroSecretBytes() {
        let count = secretBytes.count
        guard count > 0 else { return }
        secretBytes.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                _ = memset_s(base, count, 0, count)
            }
        }
        secretBytes.removeAll(keepingCapacity: false)
    }

    private func registerConnection(_ connection: NWConnection) {
        if stopped {
            connection.cancel()
            return
        }
        activeConnections[ObjectIdentifier(connection)] = connection
    }

    private func unregisterConnection(_ connection: NWConnection) {
        activeConnections.removeValue(forKey: ObjectIdentifier(connection))
    }

    private func currentSecretString() -> String? {
        guard !stopped, !secretBytes.isEmpty else { return nil }
        return String(bytes: secretBytes, encoding: .utf8)
    }

    private func handleClientConnection(_ client: NWConnection) {
        guard !stopped else {
            client.cancel()
            return
        }
        registerConnection(client)
        client.start(queue: networkQueue)

        Task {
            defer {
                client.cancel()
                unregisterConnection(client)
            }
            await serveSingleConnection(client)
        }
    }

    private func serveSingleConnection(_ client: NWConnection) async {
        do {
            guard let (headerBytes, initialBody) = try await readHTTPHead(from: client, maxBytes: 65_536) else {
                return
            }
            guard let secret = currentSecretString() else {
                await sendSimpleResponse(to: client, status: "503 Service Unavailable", body: "Vault proxy stopped.")
                return
            }
            let rewritten: RewrittenRequest
            do {
                rewritten = try Self.rewriteIncomingRequest(
                    headerBytes: headerBytes,
                    upstream: upstream,
                    authHeader: authHeader,
                    expectedPlaceholder: placeholderToken,
                    realSecret: secret
                )
            } catch let error as RewriteFailure {
                await sendSimpleResponse(to: client, status: error.httpStatus, body: error.message)
                return
            }

            let upstreamParams: NWParameters = upstream.useTLS ? .tls : .tcp
            guard let nwPort = NWEndpoint.Port(rawValue: upstream.port) else {
                await sendSimpleResponse(to: client, status: "502 Bad Gateway", body: "Invalid upstream port.")
                return
            }
            let server = NWConnection(
                host: NWEndpoint.Host(upstream.host),
                port: nwPort,
                using: upstreamParams
            )
            registerConnection(server)
            defer {
                server.cancel()
                unregisterConnection(server)
            }

            try await startConnection(server)
            var initialPacket = rewritten.headerData
            if !initialBody.isEmpty {
                initialPacket.append(initialBody)
            }
            try await Self.sendAll(initialPacket, on: server)

            if rewritten.isUpgrade {
                // Bidirectional raw byte tunnel for WebSocket / HTTP Upgrade.
                // Cancel both NWConnections inside the task group as soon as
                // either side closes so the peer's pending receive wakes up.
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        await Self.pumpRaw(from: client, to: server)
                    }
                    group.addTask {
                        await Self.pumpRaw(from: server, to: client)
                    }
                    await group.next()
                    group.cancelAll()
                    client.cancel()
                    server.cancel()
                }
                return
            }

            // Pump client request body concurrently with upstream response streaming
            // so full-duplex/chunked uploads and SSE responses work without deadlocks.
            enum Direction: Sendable {
                case requestBody
                case response
            }
            await withTaskGroup(of: Direction.self) { group in
                group.addTask {
                    await Self.pumpClientRequestBody(
                        from: client,
                        to: server,
                        initialBody: initialBody,
                        contentLength: rewritten.contentLength,
                        isChunked: rewritten.isChunked
                    )
                    return .requestBody
                }
                group.addTask {
                    await self.forwardUpstreamResponse(from: server, to: client)
                    return .response
                }
                while let finished = await group.next() {
                    if finished == .response {
                        // Upstream response is complete (Connection: close).
                        // Send a clean FIN to the client, then cancel any
                        // lingering client upload read so the group finishes promptly.
                        try? await Self.sendFinalEmpty(on: client)
                        group.cancelAll()
                        client.cancel()
                        server.cancel()
                        break
                    }
                }
            }
        } catch {
            // Never log headers, secrets, or request/response bodies.
            await sendSimpleResponse(to: client, status: "502 Bad Gateway", body: "Upstream connection failed.")
        }
    }

    private func forwardUpstreamResponse(from server: NWConnection, to client: NWConnection) async {
        do {
            guard let (responseHead, initialBody) = try await readHTTPHead(from: server, maxBytes: 65_536) else {
                return
            }
            // Enforce strict no-cross-origin redirect policy on 3xx responses.
            if let blockedReason = Self.crossOriginRedirectRejection(responseHead: responseHead, upstream: upstream) {
                await sendSimpleResponse(to: client, status: "502 Bad Gateway", body: blockedReason)
                return
            }
            try await Self.sendAll(responseHead, on: client)
            if !initialBody.isEmpty {
                try await Self.sendAll(initialBody, on: client)
            }
            await Self.pumpRaw(from: server, to: client)
        } catch {
            client.cancel()
        }
    }

    // MARK: - HTTP Parsing, Rewriting & Security Validation (Testable Pure Logic)

    private struct RewriteFailure: Error {
        let httpStatus: String
        let message: String
    }

    private struct RewrittenRequest: Sendable {
        let headerData: Data
        let isUpgrade: Bool
        let contentLength: Int?
        let isChunked: Bool
    }

    private static func rewriteIncomingRequest(
        headerBytes: Data,
        upstream: UpstreamTarget,
        authHeader: VaultAuthHeader,
        expectedPlaceholder: String,
        realSecret: String
    ) throws -> RewrittenRequest {
        guard let headString = String(data: headerBytes, encoding: .utf8) else {
            throw RewriteFailure(httpStatus: "400 Bad Request", message: "Invalid HTTP headers.")
        }
        let lines = headString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw RewriteFailure(httpStatus: "400 Bad Request", message: "Missing HTTP request line.")
        }
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            throw RewriteFailure(httpStatus: "400 Bad Request", message: "Malformed HTTP request line.")
        }
        let method = String(parts[0])
        let rawTarget = String(parts[1])
        let version = String(parts[2])
        guard version.hasPrefix("HTTP/1.") else {
            throw RewriteFailure(httpStatus: "505 HTTP Version Not Supported", message: "Only HTTP/1.x is supported.")
        }

        let resolvedTarget: String
        do {
            resolvedTarget = try VaultLaunchSpec.resolveUpstreamRequestTarget(
                basePath: upstream.basePath,
                requestTarget: rawTarget
            )
        } catch {
            throw RewriteFailure(httpStatus: "400 Bad Request", message: "Blocked unsafe request path.")
        }

        let targetHeaderLower = authHeader.httpHeaderName.lowercased()
        let expectedHeaderValue = authHeader.usesBearerPrefix ? "Bearer \(expectedPlaceholder)" : expectedPlaceholder
        let replacementHeaderValue = authHeader.usesBearerPrefix ? "Bearer \(realSecret)" : realSecret

        var matchedAuth = false
        var isUpgrade = false
        var contentLength: Int?
        var isChunked = false
        var outHeaders: [(String, String)] = []

        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else {
                throw RewriteFailure(httpStatus: "400 Bad Request", message: "Malformed header.")
            }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            let lower = name.lowercased()

            if lower == targetHeaderLower {
                let candidate: String
                if authHeader.usesBearerPrefix {
                    if value.count >= 7, value.prefix(7).lowercased() == "bearer " {
                        candidate = "Bearer " + String(value.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                    } else {
                        candidate = value
                    }
                } else {
                    candidate = value
                }
                guard constantTimeEquals(Array(candidate.utf8), Array(expectedHeaderValue.utf8)) else {
                    throw RewriteFailure(httpStatus: "401 Unauthorized", message: "Invalid session token.")
                }
                matchedAuth = true
                outHeaders.append((authHeader.httpHeaderName, replacementHeaderValue))
                continue
            }
            if lower == "host" {
                continue
            }
            if lower == "proxy-connection" || lower == "proxy-authorization" {
                continue
            }
            if lower == "connection" {
                if value.lowercased().contains("upgrade") {
                    isUpgrade = true
                    outHeaders.append((name, value))
                }
                continue
            }
            if lower == "upgrade" {
                isUpgrade = true
                outHeaders.append((name, value))
                continue
            }
            if lower == "content-length" {
                contentLength = Int(value)
            }
            if lower == "transfer-encoding", value.lowercased().contains("chunked") {
                isChunked = true
            }
            outHeaders.append((name, value))
        }

        guard matchedAuth else {
            throw RewriteFailure(httpStatus: "401 Unauthorized", message: "Missing session token.")
        }

        var rebuilt = "\(method) \(resolvedTarget) \(version)\r\n"
        rebuilt += "Host: \(upstream.hostHeaderValue)\r\n"
        if !isUpgrade {
            rebuilt += "Connection: close\r\n"
        }
        for (name, value) in outHeaders {
            rebuilt += "\(name): \(value)\r\n"
        }
        rebuilt += "\r\n"
        return RewrittenRequest(
            headerData: Data(rebuilt.utf8),
            isUpgrade: isUpgrade,
            contentLength: contentLength,
            isChunked: isChunked
        )
    }

    private static func crossOriginRedirectRejection(responseHead: Data, upstream: UpstreamTarget) -> String? {
        guard let headString = String(data: responseHead, encoding: .utf8) else { return nil }
        let lines = headString.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2, let code = Int(parts[1]), (300...399).contains(code) else {
            return nil
        }
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard name == "location" else { continue }
            let rawLocation = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // Relative path redirect stays on the same origin; verify no protocol-relative `//evil.com`.
            if rawLocation.hasPrefix("/") && !rawLocation.hasPrefix("//") {
                return nil
            }
            guard
                let components = URLComponents(string: rawLocation),
                let scheme = components.scheme?.lowercased(),
                let host = components.host?.lowercased(), !host.isEmpty else {
                return "Cross-origin redirect blocked by CtrlXVault."
            }
            let port = UInt16(components.port ?? (scheme == "https" ? 443 : 80))
            let targetOrigin = "\(scheme)://\(host):\(port)"
            if targetOrigin != upstream.originKey {
                return "Cross-origin redirect to '\(host)' blocked by CtrlXVault."
            }
        }
        return nil
    }

    public static func constantTimeEquals(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for index in 0..<lhs.count {
            diff |= lhs[index] ^ rhs[index]
        }
        return diff == 0
    }

    public static func generatePlaceholderToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw VaultError.proxyFailure("Failed to generate cryptographic session token.")
        }
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return VaultLaunchSpec.tokenPrefix + hex
    }

    // MARK: - Low-level NWConnection Async Helpers

    private func startConnection(_ connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = LockedFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard resumed.trySet() else { return }
                    continuation.resume()
                case let .failed(error):
                    guard resumed.trySet() else { return }
                    continuation.resume(throwing: error)
                case .cancelled:
                    guard resumed.trySet() else { return }
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            connection.start(queue: networkQueue)
        }
    }

    private func readHTTPHead(from connection: NWConnection, maxBytes: Int) async throws -> (head: Data, remainder: Data)? {
        var buffer = Data()
        let delimiter = Data("\r\n\r\n".utf8)
        while buffer.count <= maxBytes {
            if let range = buffer.range(of: delimiter) {
                let head = Data(buffer[..<range.upperBound])
                let remainder = Data(buffer[range.upperBound...])
                return (head, remainder)
            }
            let (chunk, isComplete) = try await Self.receiveChunk(on: connection)
            if let chunk, !chunk.isEmpty {
                buffer.append(chunk)
            }
            if let range = buffer.range(of: delimiter) {
                let head = Data(buffer[..<range.upperBound])
                let remainder = Data(buffer[range.upperBound...])
                return (head, remainder)
            }
            if isComplete || (chunk?.isEmpty ?? true) {
                return nil
            }
        }
        throw VaultError.proxyFailure("HTTP headers exceeded maximum allowed size.")
    }

    private static func pumpClientRequestBody(
        from client: NWConnection,
        to server: NWConnection,
        initialBody: Data,
        contentLength: Int?,
        isChunked: Bool
    ) async {
        if let contentLength {
            var remaining = max(0, contentLength - initialBody.count)
            while remaining > 0 && !Task.isCancelled {
                do {
                    let (chunk, isComplete) = try await receiveChunk(on: client, maxLength: min(65_536, remaining))
                    if let chunk, !chunk.isEmpty {
                        try await sendAll(chunk, on: server)
                        remaining -= chunk.count
                    }
                    if isComplete || (chunk?.isEmpty ?? true) {
                        break
                    }
                } catch {
                    break
                }
            }
            return
        }
        if isChunked {
            var tracker = ChunkedTransferTracker()
            if tracker.feed(initialBody) {
                return
            }
            while !Task.isCancelled {
                do {
                    let (chunk, isComplete) = try await receiveChunk(on: client)
                    if let chunk, !chunk.isEmpty {
                        try await sendAll(chunk, on: server)
                        if tracker.feed(chunk) {
                            break
                        }
                    }
                    if isComplete || (chunk?.isEmpty ?? true) {
                        break
                    }
                } catch {
                    break
                }
            }
        }
    }

    private static func sendFinalEmpty(on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private static func pumpRaw(from source: NWConnection, to destination: NWConnection) async {
        while !Task.isCancelled {
            do {
                let (chunk, isComplete) = try await receiveChunk(on: source)
                if let chunk, !chunk.isEmpty {
                    try await sendAll(chunk, on: destination)
                }
                if isComplete || (chunk?.isEmpty ?? true) {
                    break
                }
            } catch {
                break
            }
        }
    }

    private static func receiveChunk(on connection: NWConnection, maxLength: Int = 65_536) async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: (data, isComplete))
                }
            }
        }
    }

    private static func sendAll(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func sendSimpleResponse(to client: NWConnection, status: String, body: String) async {
        let bodyData = Data(body.utf8)
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var full = Data(response.utf8)
        full.append(bodyData)
        try? await Self.sendAll(full, on: client)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var set = false

    func trySet() -> Bool {
        lock.withLock {
            if set { return false }
            set = true
            return true
        }
    }
}

/// Minimal RFC 9112 §7.1 HTTP/1.1 chunked transfer framing tracker that detects
/// the terminating `0[;ext]\r\n[trailers]\r\n` boundary without buffering payload.
struct ChunkedTransferTracker: Sendable {
    private enum State {
        case readingSizeLine
        case readingData(remaining: Int)
        case readingDataCRLF(remaining: Int)
        case readingTrailers
        case done
    }

    private var state: State = .readingSizeLine
    private var lineBuffer = Data()

    /// Feeds bytes and returns `true` once the final zero-length chunk and its
    /// terminating trailer CRLF have been consumed.
    mutating func feed(_ bytes: Data) -> Bool {
        guard !bytes.isEmpty else { return stateIsDone }
        var index = bytes.startIndex
        while index < bytes.endIndex {
            switch state {
            case .done:
                return true
            case .readingSizeLine:
                lineBuffer.append(bytes[index])
                index = bytes.index(after: index)
                if lineBuffer.count >= 2,
                   lineBuffer[lineBuffer.endIndex - 2] == 0x0D,
                   lineBuffer[lineBuffer.endIndex - 1] == 0x0A {
                    let lineData = lineBuffer.dropLast(2)
                    lineBuffer.removeAll(keepingCapacity: true)
                    // swiftlint:disable:next optional_data_string_conversion - Decode the size even if an ignored chunk extension contains non-UTF-8 bytes.
                    let lineString = String(decoding: lineData, as: UTF8.self)
                    let hexPart = lineString.split(separator: ";", maxSplits: 1).first?
                        .trimmingCharacters(in: .whitespaces) ?? ""
                    guard let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                        state = .done
                        return true
                    }
                    if chunkSize == 0 {
                        state = .readingTrailers
                    } else {
                        state = .readingData(remaining: chunkSize)
                    }
                }
            case let .readingData(remaining):
                let available = bytes.distance(from: index, to: bytes.endIndex)
                let take = min(remaining, available)
                index = bytes.index(index, offsetBy: take)
                let left = remaining - take
                if left == 0 {
                    state = .readingDataCRLF(remaining: 2)
                } else {
                    state = .readingData(remaining: left)
                }
            case let .readingDataCRLF(remaining):
                let available = bytes.distance(from: index, to: bytes.endIndex)
                let take = min(remaining, available)
                index = bytes.index(index, offsetBy: take)
                let left = remaining - take
                if left == 0 {
                    state = .readingSizeLine
                } else {
                    state = .readingDataCRLF(remaining: left)
                }
            case .readingTrailers:
                lineBuffer.append(bytes[index])
                index = bytes.index(after: index)
                if lineBuffer.count >= 2,
                   lineBuffer[lineBuffer.endIndex - 2] == 0x0D,
                   lineBuffer[lineBuffer.endIndex - 1] == 0x0A {
                    let isEmptyLine = lineBuffer.count == 2
                    lineBuffer.removeAll(keepingCapacity: true)
                    if isEmptyLine {
                        state = .done
                        return true
                    }
                }
            }
        }
        return stateIsDone
    }

    private var stateIsDone: Bool {
        if case .done = state { return true }
        return false
    }
}

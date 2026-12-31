import Clocks
import CtrlxNetworking
import Dependencies
import DependenciesMacros
import Foundation

public struct RelaySpeedTestProgress: Sendable, Equatable {
    public enum Phase: String, Sendable { case connecting, latency, upload, download }
    public var phase: Phase
    public var fraction: Double
    public init(phase: Phase, fraction: Double = 0) {
        self.phase = phase
        self.fraction = fraction
    }
}

public struct RelaySpeedTestResult: Sendable, Equatable {
    public let connectionMilliseconds: Double
    public let latencyMilliseconds: [Double]
    public let uploadMbps: Double
    public let downloadMbps: Double
    public let measuredAt: Date

    public init(connectionMilliseconds: Double, latencyMilliseconds: [Double], uploadMbps: Double, downloadMbps: Double, measuredAt: Date = Date()) {
        self.connectionMilliseconds = connectionMilliseconds
        self.latencyMilliseconds = latencyMilliseconds
        self.uploadMbps = uploadMbps
        self.downloadMbps = downloadMbps
        self.measuredAt = measuredAt
    }

    public var averageLatency: Double {
        latencyMilliseconds.isEmpty ? 0 : latencyMilliseconds.reduce(0, +) / Double(latencyMilliseconds.count)
    }

    public var jitterMilliseconds: Double {
        let differences = zip(latencyMilliseconds, latencyMilliseconds.dropFirst()).map { abs($0 - $1) }
        return differences.isEmpty ? 0 : differences.reduce(0, +) / Double(differences.count)
    }
}

package struct RelaySpeedTestError: LocalizedError {
    package var message: String
    package var errorDescription: String? {
        message
    }
}

@DependencyClient
public struct RelaySpeedTestClient: Sendable {
    public var run: @Sendable (
        _ server: String, _ pairedHostIDs: [String],
        _ progress: @escaping @Sendable (RelaySpeedTestProgress) async -> Void
    ) async throws -> RelaySpeedTestResult
}

extension RelaySpeedTestClient: DependencyKey {
    public static var liveValue: Self {
        @Dependency(RelayCredentials.self) var credentials
        return Self(run: { server, hosts, progress in
            try await measure(server: server, pairedHostIDs: hosts, credentials: credentials, progress: progress)
        })
    }

    package static func endpoint(_ server: String) throws -> URL {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try RelayCredentials.storageKey(server: server, pairID: nil, role: nil)
        guard var url = URLComponents(string: server) else { throw URLError(.badURL) }
        url.scheme = ["https", "wss"].contains(url.scheme?.lowercased() ?? "") ? "https" : "http"
        while url.path.hasSuffix("/") {
            url.path.removeLast()
        }
        url.path += "/api/speed-test"
        guard let result = url.url else { throw URLError(.badURL) }
        return result
    }

    package static func measure(
        server: String, pairedHostIDs: [String], credentials: RelayCredentials,
        timeout: Duration = .seconds(90), clock: AnyClock<Duration> = AnyClock(ContinuousClock()),
        progress: @escaping @Sendable (RelaySpeedTestProgress) async -> Void
    ) async throws -> RelaySpeedTestResult {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        var request = try URLRequest(url: endpoint(server), cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        var token = try await credentials.load(server, nil, nil)
        if token == nil {
            for host in pairedHostIDs {
                token = try await credentials.load(server, host, "viewer")
                if token != nil {
                    break
                }
            }
        }
        if let token {
            try RelayCredentials.requireSecureTransport(server)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: RelaySpeedTestRedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let input = request
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: RelaySpeedTestResult.self) { group in
                group.addTask { try await transfer(request: input, session: session, progress: progress) }
                group.addTask {
                    try await clock.sleep(for: timeout)
                    throw URLError(.timedOut)
                }
                do {
                    guard let result = try await group.next() else { throw CancellationError() }
                    group.cancelAll()
                    return result
                } catch {
                    session.invalidateAndCancel()
                    group.cancelAll()
                    throw error
                }
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    private static func transfer(
        request: URLRequest, session: URLSession,
        progress: @escaping @Sendable (RelaySpeedTestProgress) async -> Void
    ) async throws -> RelaySpeedTestResult {
        await progress(.init(phase: .connecting))
        let started = ContinuousClock.now
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            struct Failure: Decodable { let reason: String }
            if http.statusCode != 404, let failure = try? JSONDecoder().decode(Failure.self, from: data) {
                throw RelaySpeedTestError(message: failure.reason)
            }
            throw httpError(http.statusCode)
        }
        let config = try JSONDecoder().decode(RelaySpeedTestConfiguration.self, from: data)
        guard config.isSupported else { throw RelaySpeedTestError(message: "This Relay uses an unsupported speed test version.") }
        var websocket = request
        guard let requestURL = request.url, var url = URLComponents(url: requestURL, resolvingAgainstBaseURL: false) else { throw URLError(.badURL) }
        url.scheme = url.scheme == "https" ? "wss" : "ws"
        websocket.url = url.url
        let socket = session.webSocketTask(with: websocket)
        socket.maximumMessageSize = RelaySpeedTestConfiguration.maximumChunkBytes
        defer { socket.cancel(with: .normalClosure, reason: nil) }
        socket.resume()
        do {
            try await expect(.ready, from: socket)
        } catch {
            if let response = socket.response as? HTTPURLResponse, response.statusCode != 101 {
                throw httpError(response.statusCode)
            }
            throw error
        }
        let connection = seconds(started.duration(to: .now)) * 1_000
        var latencies: [Double] = []
        for index in 0..<RelaySpeedTestConfiguration.pingCount {
            try Task.checkCancellation()
            await progress(.init(phase: .latency, fraction: Double(index) / Double(RelaySpeedTestConfiguration.pingCount)))
            let start = ContinuousClock.now
            try await socket.send(.string(RelaySpeedTestControl.ping.rawValue))
            try await expect(.pong, from: socket)
            latencies.append(seconds(start.duration(to: .now)) * 1_000)
        }
        try await socket.send(.string(RelaySpeedTestControl.upload.rawValue))
        try await expect(.upload, from: socket)
        await progress(.init(phase: .upload))
        let payload = Data(repeating: 0xA5, count: config.chunkBytes)
        let uploadStart = ContinuousClock.now
        for offset in stride(from: 0, to: config.payloadBytes, by: config.chunkBytes) {
            try await socket.send(.data(payload))
            await progress(.init(phase: .upload, fraction: Double(offset + config.chunkBytes) / Double(config.payloadBytes)))
        }
        try await expect(.uploaded, from: socket)
        let upload = Double(config.payloadBytes * 8) / seconds(uploadStart.duration(to: .now)) / 1_000_000
        await progress(.init(phase: .download))
        let downloadStart = ContinuousClock.now
        try await socket.send(.string(RelaySpeedTestControl.download.rawValue))
        var received = 0
        while received < config.payloadBytes {
            let message = try await socket.receive()
            guard case let .data(data) = message, data.count == config.chunkBytes else {
                throw responseError(message)
            }
            received += data.count
            await progress(.init(phase: .download, fraction: Double(received) / Double(config.payloadBytes)))
        }
        try await expect(.finished, from: socket)
        let download = Double(received * 8) / seconds(downloadStart.duration(to: .now)) / 1_000_000
        return .init(connectionMilliseconds: connection, latencyMilliseconds: latencies, uploadMbps: upload, downloadMbps: download)
    }

    private static func expect(_ control: RelaySpeedTestControl, from socket: URLSessionWebSocketTask) async throws {
        let message = try await socket.receive()
        guard case let .string(text) = message, text == control.rawValue else { throw responseError(message) }
    }

    private static func responseError(_ message: URLSessionWebSocketTask.Message) -> RelaySpeedTestError {
        if case let .string(text) = message, text.hasPrefix(RelaySpeedTestControl.errorPrefix) {
            return .init(message: String(text.dropFirst(RelaySpeedTestControl.errorPrefix.count)))
        }
        return .init(message: "The Relay returned an invalid speed test response.")
    }

    private static func httpError(_ status: Int) -> RelaySpeedTestError {
        let message = switch status {
        case 200..<300: "The Relay did not upgrade the speed-test connection. Check the proxy's WebSocket settings."
        case 404: "This Relay does not support speed tests yet. Update the Relay server and try again."
        case 429: "Too many Relay speed tests. Wait a minute and try again."
        case 401,
             403: "Relay access was denied. Check the access key or pair this device again."
        case 300..<400: "Relay speed tests do not follow redirects. Use the Relay's direct server URL."
        default: "Relay speed test failed (HTTP \(status))."
        }
        return .init(message: message)
    }

    private static func seconds(_ duration: Duration) -> Double {
        max(0.000_001, Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1E18)
    }
}

final private class RelaySpeedTestRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    package func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

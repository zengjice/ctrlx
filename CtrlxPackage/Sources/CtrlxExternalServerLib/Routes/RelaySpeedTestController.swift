import CtrlxNetworking
import Foundation
import Vapor

/// An independent connection: diagnostics never registers or replaces a paired peer.
struct RelaySpeedTestController: RouteCollection {
    private let probeBudget = RelayAccountIngressBudget()
    let configuration: RelaySpeedTestConfiguration

    init(configuration: RelaySpeedTestConfiguration = .init()) {
        self.configuration = configuration
    }

    func boot(routes: RoutesBuilder) throws {
        routes.get("speed-test") { req async throws -> Response in
            let upgrading = req.headers.first(name: .upgrade)?.lowercased() == "websocket"
            let access = req.application.relayAccess
            let principal: RelayPrincipal?
            do {
                if let access {
                    principal = try await req.application.relayAccessLimits.authenticate(
                        req, using: access, operation: upgrading ? "speed-test" : "speed-test-info", limit: upgrading ? 6 : 30
                    )
                    if let principal {
                        _ = try await access.admit(principal, bytes: 0)
                    }
                } else {
                    principal = nil
                    try await req.application.relayAccessLimits.checkAnonymous(
                        req, operation: upgrading ? "speed-test" : "speed-test-info", limit: upgrading ? 6 : 30
                    )
                }
                if upgrading {
                    try await req.application.relayAccessLimits.check("speed-test:global", limit: 12)
                }
            } catch {
                let failure = relayAccessFailure(error, using: access)
                let status: HTTPResponseStatus = switch failure.code {
                case .authenticationRequired: .unauthorized
                case .rateLimited: .tooManyRequests
                case .quotaExceeded: .paymentRequired
                case .unavailable: .serviceUnavailable
                default: .forbidden
                }
                throw Abort(status, reason: failure.message)
            }
            let response = Response(status: upgrading ? .switchingProtocols : .ok)
            response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
            if upgrading {
                response.upgrader = RelayWebSocketUpgrader { socket in
                    start(socket: socket, access: access, principal: principal)
                }
            } else {
                response.headers.contentType = .json
                response.body = try .init(data: JSONEncoder().encode(configuration))
            }
            return response
        }
    }

    private func start(socket: WebSocket, access: RelayAccessService?, principal: RelayPrincipal?) {
        let queue = RelayInboundQueue(
            maximumPendingFrames: 32, maximumPendingBytes: configuration.payloadBytes + 4_096
        )
        // Bound all probe inboxes together without consuming live peers' inbox budget.
        if !queue.configureAccountBudget(probeBudget, account: "speed-test") {
            socket.close(code: .policyViolation, promise: nil)
            return
        }
        queue.activate()
        let receive: @Sendable (WebSocket, RelayInboundFrame) -> Void = { socket, frame in
            guard frame.data.count <= configuration.chunkBytes, queue.enqueue(frame) != .overflow else {
                queue.finish()
                socket.close(code: .policyViolation, promise: nil)
                return
            }
        }
        socket.onText { receive($0, .init(data: Data($1.utf8), kind: .text)) }
        socket.onBinary { receive($0, .init(data: Data(buffer: $1), kind: .binary)) }
        let session = RelaySpeedTestSession(socket: socket, configuration: configuration, access: access, principal: principal, queue: queue)
        let worker = Task {
            await session.begin()
            await queue.consume { event in
                if case let .frame(frame) = event {
                    await session.receive(frame)
                }
            }
            if let access, let principal {
                // Flush outside the potentially cancelled worker task after all
                // in-flight probe accounting has completed.
                await Task { await access.flush(account: principal.accountID) }.value
            }
        }
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(90)) } catch { return }
            queue.finish()
            socket.close(code: .goingAway, promise: nil)
        }
        socket.onClose.whenComplete { _ in
            queue.finish()
            worker.cancel()
            deadline.cancel()
        }
    }
}

private actor RelaySpeedTestSession {
    private enum Phase { case latency, upload, download, finished }
    private let socket: WebSocket
    private let configuration: RelaySpeedTestConfiguration
    private let access: RelayAccessService?
    private let principal: RelayPrincipal?
    private let queue: RelayInboundQueue
    private var phase = Phase.latency
    private var pings = 0
    private var uploaded = 0

    init(socket: WebSocket, configuration: RelaySpeedTestConfiguration, access: RelayAccessService?, principal: RelayPrincipal?, queue: RelayInboundQueue) {
        self.socket = socket
        self.configuration = configuration
        self.access = access
        self.principal = principal
        self.queue = queue
    }

    func begin() async {
        do { try await socket.send(RelaySpeedTestControl.ready.rawValue) }
        catch { queue.finish() }
    }

    func receive(_ frame: RelayInboundFrame) async {
        do {
            try Task.checkCancellation()
            guard !socket.isClosed else { return }
            let control = frame.kind == .text ? String(data: frame.data, encoding: .utf8).flatMap(RelaySpeedTestControl.init(rawValue:)) : nil
            switch (phase, control, frame.kind) {
            case (.latency, .ping, .text) where pings < RelaySpeedTestConfiguration.pingCount:
                pings += 1
                try await socket.send(RelaySpeedTestControl.pong.rawValue)
            case (.latency, .upload, .text) where pings == RelaySpeedTestConfiguration.pingCount:
                phase = .upload
                try await socket.send(RelaySpeedTestControl.upload.rawValue)
            case (.upload, nil, .binary) where frame.data.count == configuration.chunkBytes && uploaded < configuration.payloadBytes:
                try await account(frame.data.count)
                uploaded += frame.data.count
                if uploaded == configuration.payloadBytes {
                    phase = .download
                    try await socket.send(RelaySpeedTestControl.uploaded.rawValue)
                }
            case (.download, .download, .text):
                phase = .finished
                let data = Data(repeating: 0xA5, count: configuration.chunkBytes)
                for _ in stride(from: 0, to: configuration.payloadBytes, by: configuration.chunkBytes) {
                    try Task.checkCancellation()
                    try await account(data.count)
                    try await socket.send(raw: data, opcode: .binary)
                }
                if let access, let principal {
                    await access.flush(account: principal.accountID)
                }
                try await socket.send(RelaySpeedTestControl.finished.rawValue)
                queue.finish()
                socket.close(code: .normalClosure, promise: nil)
            default:
                throw Abort(.badRequest, reason: "Invalid speed test sequence.")
            }
        } catch is CancellationError {
            queue.finish()
        } catch {
            let reason = if let failure = error as? RelayAccessFailure {
                relayAccessFailure(failure, using: access).message
            } else {
                "The Relay could not complete this speed test."
            }
            try? await socket.send(RelaySpeedTestControl.errorPrefix + reason)
            queue.finish()
            socket.close(code: .policyViolation, promise: nil)
        }
    }

    private func account(_ bytes: Int) async throws {
        if let access, let principal {
            try await access.pace(principal, bytes: bytes)
            _ = try await access.admit(principal, bytes: bytes)
        }
    }
}

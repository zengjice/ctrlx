import Foundation
import NIOCore
import NIOWebSocket
import Testing
import VaporTesting
@testable import CtrlxExternalServerLib

@Suite("Relay WebSocket close deadline")
struct RelayWebSocketCloseTests {
    @Test("A peer that ignores close is forcibly disconnected after the grace period")
    func unacknowledgedClose() throws {
        let channel = EmbeddedChannel(handler: RelayWebSocketCloseHandler())
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 8080)).wait()
        defer { _ = try? channel.finish(acceptAlreadyClosed: true) }

        // Ordinary outbound traffic must not start the close deadline.
        try channel.writeOutbound(WebSocketFrame(fin: true, opcode: .binary, data: channel.allocator.buffer(capacity: 0)))
        channel.embeddedEventLoop.advanceTime(by: .seconds(10))
        #expect(channel.isActive)

        try channel.writeOutbound(WebSocketFrame(fin: true, opcode: .connectionClose, data: channel.allocator.buffer(capacity: 0)))
        channel.embeddedEventLoop.advanceTime(by: .seconds(4))
        #expect(channel.isActive)
        // Repeated close frames must not extend the deadline.
        try channel.writeOutbound(WebSocketFrame(fin: true, opcode: .connectionClose, data: channel.allocator.buffer(capacity: 0)))
        channel.embeddedEventLoop.advanceTime(by: .seconds(1))
        #expect(!channel.isActive)
    }
}

extension EnvSerializedSuites {
    @Suite("Relay WebSocket route path contract", .serialized)
    struct RelayWebSocketRoutePathTests {
        @Test("Relay exposes WebSocket upgrade only at /api/ws and rejects wrong paths with 404")
        func rejectsWrongWebSocketPathsAndAcceptsCanonicalPath() async throws {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-ws-route-tests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            try await withApp(configure: { app in
                try await configure(app, env: ["DATA_DIRECTORY": tempDir.path])
            }) { app in
                try await app.testing().test(.GET, "ws") { res in
                    #expect(res.status == .notFound)
                }
                try await app.testing().test(.GET, "api/wrong-ws") { res in
                    #expect(res.status == .notFound)
                }
                try await app.testing().test(.GET, "api/ws") { res in
                    #expect(res.status == .switchingProtocols)
                }
            }
        }
    }
}

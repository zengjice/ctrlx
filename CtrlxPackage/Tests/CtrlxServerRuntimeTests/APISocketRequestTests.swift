#if os(macOS)
    @testable import CtrlxCore
    import Darwin
    import Foundation
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime

    @Suite("API socket request framing", .serialized)
    struct APISocketRequestTests {
        @Test
        func delayedFirstByteWaitsForTheRequest() async throws {
            try await withSocketPair(nonblocking: true) { receiver, sender in
                let expected = Data(#"{"id":"delayed","method":"system.ping","params":{}}"#.utf8)
                let reader = Task.detached { try LiveAPISocketServer.readRequest(receiver) }
                try await Task.sleep(for: .milliseconds(40))
                try LiveAPISocketServer.writeResponse(expected + Data([10]), to: sender)
                #expect(try await reader.value == expected)
            }
        }

        @Test
        func fragmentedRequestWaitsForTheNewline() async throws {
            try await withSocketPair(nonblocking: true) { receiver, sender in
                let expected = Data(#"{"id":"fragmented","method":"system.ping","params":{}}"#.utf8)
                try LiveAPISocketServer.writeResponse(Data(expected.prefix(1)), to: sender)
                let reader = Task.detached { try LiveAPISocketServer.readRequest(receiver) }
                try await Task.sleep(for: .milliseconds(40))
                try LiveAPISocketServer.writeResponse(Data(expected.dropFirst()) + Data([10]), to: sender)
                #expect(try await reader.value == expected)
            }
        }

        @Test
        func persistentConnectionKeepsEachFrameSeparate() async throws {
            try await withSocketPair { receiver, sender in
                let first = Data(#"{"id":"first"}"#.utf8)
                let second = Data(#"{"id":"second"}"#.utf8)
                try LiveAPISocketServer.writeResponse(first + Data([10]) + second + Data([10]), to: sender)
                #expect(try LiveAPISocketServer.readRequest(receiver) == first)
                #expect(try LiveAPISocketServer.readRequest(receiver) == second)
            }
        }

        @Test
        func emptyDisconnectEndsTheConnection() async throws {
            try await withSocketPair { receiver, sender in
                try #require(shutdown(sender, SHUT_WR) == 0)
                #expect(try LiveAPISocketServer.readRequest(receiver) == nil)
            }
        }

        @Test
        func disconnectDuringAFrameDoesNotReturnAPartialRequest() async throws {
            try await withSocketPair { receiver, sender in
                try LiveAPISocketServer.writeResponse(Data(#"{"id":"unfinished""#.utf8), to: sender)
                try #require(shutdown(sender, SHUT_WR) == 0)
                #expect(throws: APISocketError.self) {
                    try LiveAPISocketServer.readRequest(receiver)
                }
            }
        }

        private func withSocketPair(
            nonblocking: Bool = false,
            operation: (Int32, Int32) async throws -> Void
        ) async throws {
            var sockets: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
            defer {
                close(sockets[0])
                close(sockets[1])
            }
            for fd in sockets {
                try #require(fcntl(fd, F_SETFD, FD_CLOEXEC) == 0)
                try LiveAPISocketServer.configureConnection(fd)
            }
            if nonblocking {
                let flags = fcntl(sockets[0], F_GETFL)
                try #require(flags >= 0)
                try #require(fcntl(sockets[0], F_SETFL, flags | O_NONBLOCK) == 0)
            }
            try await operation(sockets[0], sockets[1])
        }
    }
#endif

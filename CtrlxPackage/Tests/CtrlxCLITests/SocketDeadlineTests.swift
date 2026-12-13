import ArgumentParser
import Darwin
import Foundation
import Testing
@testable import CtrlxCLI

/// Blocking CLI calls and listener tasks must not exhaust the cooperative executor.
@Suite("CLI socket deadlines", .serialized, .timeLimit(.minutes(1)))
struct SocketDeadlineTests {
    private struct Listener: Sendable {
        let path = "/tmp/ctrlx-cli-deadline-\(UUID()).sock"
        let fd: Int32

        init() throws {
            self.fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EMFILE) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            path.withCString { pointer in
                withUnsafeMutablePointer(to: &address.sun_path) {
                    UnsafeMutableRawPointer($0).copyMemory(from: pointer, byteCount: path.utf8.count + 1)
                }
            }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0, listen(fd, 64) == 0 else {
                close(fd)
                unlink(path)
                throw POSIXError(.EINVAL)
            }
        }

        func stop() {
            shutdown(fd, SHUT_RDWR)
            close(fd)
            unlink(path)
        }
    }

    @Test(arguments: [false, true])
    func stalledReadOrWriteUsesFractionalDeadline(_ largeRequest: Bool) throws {
        let listener = try Listener()
        defer { listener.stop() }
        let request = JSONRPCRequest(id: "bounded", method: "system.ping", params: largeRequest ? ["payload": .string(String(repeating: "x", count: 2 * 1_024 * 1_024))] : [:])
        let start = ContinuousClock.now
        do {
            _ = try SocketClient.send(request, socketPath: listener.path, timeoutSeconds: 0.15)
            Issue.record("Silent peer should time out")
        } catch {
            guard case CLIError.responseTimeout = error else { throw error }
        }
        #expect(start.duration(to: .now) < .seconds(1))
    }

    @Test(arguments: ["ping", "identify"])
    func diagnosticCommandsBoundSilentServer(_ command: String) throws {
        let listener = try Listener()
        defer { listener.stop() }
        let start = ContinuousClock.now
        if command == "ping" {
            #expect(throws: CLIError.self) {
                try PingCommand.parse(["--socket", listener.path]).run()
            }
        } else {
            #expect(throws: ExitCode.self) {
                try IdentifyCommand.parse(["--socket", listener.path, "--json"]).run()
            }
        }
        #expect(start.duration(to: .now) >= .seconds(4))
        #expect(start.duration(to: .now) < .seconds(8))
    }

    @Test(arguments: [false, true])
    func waitReadyHonorsTotalDeadlineWithSilentOrAbsentServer(_ silent: Bool) throws {
        let listener = try Listener()
        defer { listener.stop() }
        let command = try WaitReadyCommand.parse([
            "--socket", silent ? listener.path : listener.path + ".missing",
            "--timeout", "0.15", "--interval", "10",
        ])
        let start = ContinuousClock.now
        #expect(throws: ExitCode.self) { try command.run() }
        #expect(start.duration(to: .now) < .seconds(1))
    }

    @Test(arguments: ["0", "-1", "nan", "inf"])
    func invalidWaitOptionsFailBeforeConnecting(_ value: String) {
        for option in ["--timeout", "--interval"] {
            #expect(throws: (any Error).self) { _ = try WaitReadyCommand.parse([option, value]) }
        }
    }

    @Test
    func editorCanStillWaitForUserInput() async throws {
        let listener = try Listener()
        defer { listener.stop() }
        let responder = Task.detached {
            let fd = accept(listener.fd, nil, nil)
            guard fd >= 0 else { throw POSIXError(.ECONNABORTED) }
            defer { close(fd) }
            var byte: UInt8 = 0
            while read(fd, &byte, 1) == 1, byte != 10 { }
            try await Task.sleep(for: .seconds(5.2))
            let data = try JSONEncoder().encode(JSONRPCResponse.ok(id: "editor")) + Data([10])
            return data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        }
        let response = try SocketClient.send(.init(id: "editor", method: "editor.open", params: [:]), socketPath: listener.path)
        #expect(response.ok)
        #expect(try await responder.value > 0)
    }

    @Test(arguments: [128, 40_000, 128 * 1_024 - 2_048])
    func orbieWorkflowShowReadsSmallAndLargeDefinitions(inputBytes: Int) async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("plugin/ctrlx/skills/ctrlx-cli/references/workflow-example.json")
        var definition = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: file))
        definition["initialInput"] = .object(["text": .string(String(repeating: "x", count: inputBytes)), "attachmentIDs": .array([])])
        #expect(try JSONEncoder().encode(definition).count <= 128 * 1_024)
        let id = try #require(definition["id"]?.stringValue)
        let listener = try Listener()
        defer { listener.stop() }
        let payload = JSONValue.object(definition)
        let responder = reply(to: listener, result: ["definition": payload])
        do {
            try OrbieWorkflowsShowCommand.parse([id, "--socket", listener.path]).run()
            let request = try await responder.value
            #expect(request.method == "orbie.workflows.show" && request.params["id"] == .string(id))
        } catch {
            _ = try? await responder.value
            throw error
        }
    }

    @Test(arguments: [0, 1, 8, 12])
    func orbieAgentListReadsSmallAndLargePages(count: Int) async throws {
        let host = UUID().uuidString
        let code = String(repeating: #"let value = "quoted";\n"# + "\n", count: 500)
        let agents = (0..<count).map { index -> JSONValue in
            let pane = UUID().uuidString, message = UUID().uuidString
            return .object([
                "id": .string("\(host)/\(pane)"),
                "agentID": .object(["hostID": .string(host), "paneID": .string(pane)]),
                "title": .string("Review \(index)"), "project": .string("/tmp/project"),
                "updatedAt": .string("2026-11-29T00:01:00Z"), "state": .string("ready"),
                "report": .string(String(code.prefix(2_000))),
                "latestMessage": .object([
                    "id": .string(message), "status": .string("succeeded"),
                    "createdAt": .string("2026-11-29T00:00:00Z"), "completedAt": .string("2026-11-29T00:01:00Z"),
                    "text": .string(String(code.prefix(2_000))), "answer": .string(String(code.prefix(6_000))), "truncated": .bool(false),
                ]),
                "resultMessageID": .string(message), "reportTruncated": .bool(true),
                "conversationID": .string(UUID().uuidString), "runtimeID": .string("501:\(1_000 + index):100:0"),
            ])
        }
        let limit = count == 12 ? 12 : 8
        let offset = count == 1 ? 12 : 0
        let result: [String: JSONValue] = ["agents": .array(agents), "nextOffset": count == 12 ? .int(12) : .null]
        let bytes = try JSONEncoder().encode(JSONRPCResponse(id: "page", result: result)).count
        #expect(count == 12 ? bytes > 128 * 1_024 : bytes < 128 * 1_024)
        let listener = try Listener()
        defer { listener.stop() }
        let responder = reply(to: listener, result: result)
        do {
            try OrbieAgentsListCommand.parse(["--limit", String(limit), "--offset", String(offset), "--socket", listener.path]).run()
            let request = try await responder.value
            #expect(request.method == "orbie.agents.list")
            #expect(request.params["limit"] == .int(limit) && request.params["offset"] == .int(offset))
        } catch {
            _ = try? await responder.value
            throw error
        }
    }

    private func reply(to listener: Listener, result: [String: JSONValue]) -> Task<JSONRPCRequest, Error> {
        Task.detached {
            let fd = accept(listener.fd, nil, nil)
            guard fd >= 0 else { throw POSIXError(.ECONNABORTED) }
            defer { close(fd) }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            var noSIGPIPE: Int32 = 1
            guard
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout.size(ofValue: noSIGPIPE))) == 0,
                setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else { throw POSIXError(.EINVAL) }
            var data = Data(), byte: UInt8 = 0
            while read(fd, &byte, 1) == 1, byte != 10 {
                data.append(byte)
            }
            let request = try JSONDecoder().decode(JSONRPCRequest.self, from: data)
            let response = try JSONEncoder().encode(JSONRPCResponse(id: request.id, result: result)) + Data([10])
            try SocketClient.writeAll(response) { Darwin.write(fd, $0.baseAddress, $0.count) }
            return request
        }
    }
}

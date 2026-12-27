import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CodexPluginCore
#if os(macOS)
    import CryptoKit
    import Darwin
    import os
#endif

@Suite("Codex Native Control Channel & Traex Isolation")
struct CodexNativeControlTests {
    private let workspacePane = WorkspacePaneIdentity(
        serverID: "1:1",
        sessionID: UUID(),
        windowID: UUID(),
        paneID: UUID()
    )

    @Test("Four-state identity derivation enforces monotonic initialUnbound and rejects legacy nil bindings")
    func fourStateBindingIdentity() {
        let caps = CodexNativeControlCapabilities(
            threadNameSet: true,
            threadSettingsUpdate: true,
            modelList: true,
            threadReadSettings: true
        )
        let initial = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: nil, selectionState: .initial, hasHadConversation: false, selectionEpoch: 0, controlCapabilities: caps
        )
        #expect(initial.identityState == .initialUnbound)

        // Once hasHadConversation is true (or epoch > 0), initialUnbound is permanently revoked.
        let revokedInitial = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: nil, selectionState: .initial, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: caps
        )
        #expect(revokedInitial.identityState == .unknown)

        let switching = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: nil, selectionState: .switching, hasHadConversation: true, selectionEpoch: 2, controlCapabilities: caps
        )
        #expect(switching.identityState == .switching)

        let unverified = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: nil, selectionState: .unverified, hasHadConversation: true, selectionEpoch: 2, controlCapabilities: caps
        )
        #expect(unverified.identityState == .unknown)

        let verified = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: caps
        )
        #expect(verified.identityState == .verified("thr-A"))

        // Legacy binding lacking selectionState with nil conversationID -> .unknown (never .initialUnbound).
        let legacyNil = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: nil
        )
        #expect(legacyNil.identityState == .unknown)

        let legacyBound = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: "thr-legacy"
        )
        #expect(legacyBound.identityState == .verified("thr-legacy"))
    }

    @Test("Traex distribution is strictly isolated from Codex native app-server control")
    func traexStrictIsolation() async throws {
        let caps = CodexNativeControlCapabilities(
            threadNameSet: true,
            threadSettingsUpdate: true,
            modelList: true,
            threadReadSettings: true
        )
        let binding = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: caps
        )
        let context = AgentSessionControlContext(
            paneID: "%1",
            workspacePane: workspacePane,
            pluginID: "traex",
            processID: "123",
            runtimeID: "r1",
            identityState: .verified("thr-A"),
            workingDirectory: "/repo"
        )

        try await withDependencies {
            $0[CodexNativeChatClient.self].binding = { _, _ in binding }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
            $0[CodexNativeChatClient.self].rename = { _, _, _, _, _, _ in
                Issue.record("Traex must never invoke Codex native rename")
                return .applied("nope")
            }
            $0[CodexNativeChatClient.self].readModels = { _, _, _, _ in
                Issue.record("Traex must never invoke Codex native readModels")
                return nil
            }
            $0[CodexNativeChatClient.self].setModel = { _, _, _, _, _, _ in
                Issue.record("Traex must never invoke Codex native setModel")
                return .applied(.init(model: "x", effort: "y"))
            }
        } operation: {
            let traex = CodexPluginCore(distribution: .traex)
            #expect(traex.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: "r1") == nil)
            let renameOutcome = await traex.renameSessionNative("Title", context: context) { try $0() }
            if case .unsupported = renameOutcome {
                // expected
            } else {
                Issue.record("Expected .unsupported for Traex rename, got \(renameOutcome)")
            }
            let models = try await traex.readNativeModels(context, forceRefresh: false)
            #expect(models == nil)
            let modelOutcome = await traex.selectModelNative(.init(model: "gpt-5.4", effort: "high"), expectedSelection: nil, context: context) { try $0() }
            if case .unsupported = modelOutcome {
                // expected
            } else {
                Issue.record("Expected .unsupported for Traex selectModelNative, got \(modelOutcome)")
            }
            #expect(traex.modelSwitchIssue(lines: ["Test Model high · /repo"], models: [.init(id: "m", name: "Test Model", efforts: ["high"], defaultEffort: "high")])?.contains("Traex") == true)
        }
    }

    @Test("Codex native write distinguishes pre-launch beforeWrite rejection (notSent) from post-launch failure (uncertain)")
    func preLaunchVsPostLaunchOutcomeBoundary() async {
        let titleFile = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-test-title-\(UUID()).txt")
        try? Data("New Title".utf8).write(to: titleFile)
        defer { try? FileManager.default.removeItem(at: titleFile) }

        // 1. beforeWrite throws before process launches -> .notSent(fallbackEligible: false)
        await withDependencies {
            $0[ProcessRunner.self].runWithPreparedLaunch = { _, _, _, _, prepare, beforeWrite in
                _ = try await prepare()
                try await beforeWrite {
                    Issue.record("Launch should not execute when beforeWrite rejects")
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let outcome = await CodexNativeChatClient.liveValue.rename(123, "r1", "thr-A", titleFile, 7.0) { _ in
                throw AgentWorkflowError("Authorization revoked")
            }
            if case let .notSent(_, fallbackEligible) = outcome {
                #expect(!fallbackEligible)
            } else {
                Issue.record("Expected .notSent(fallbackEligible: false), got \(outcome)")
            }
        }

        // 2. Process launches, then times out / crashes -> .uncertain (NEVER .notSent)
        await withDependencies {
            $0[ProcessRunner.self].runWithPreparedLaunch = { _, _, _, _, prepare, beforeWrite in
                _ = try await prepare()
                try await beforeWrite { }
                throw ProcessRunnerError.timeout
            }
        } operation: {
            let outcome = await CodexNativeChatClient.liveValue.rename(123, "r1", "thr-A", titleFile, 7.0) { launch in
                try launch()
            }
            if case .uncertain = outcome {
                // expected
            } else {
                Issue.record("Expected .uncertain after post-launch timeout, got \(outcome)")
            }
        }
    }

    #if os(macOS)
        @Test("Native Swift Unix-socket WebSocket reader handles ping/notifications, caches model/list per server, and enforces identity/peer checks")
        func nativeSwiftUnixSocketModelReader() async throws {
            CodexNativeSocketClient.clearModelListCacheForTesting()
            let dir = "/tmp/ctrlx-ws-test-\(UUID().uuidString.prefix(8))"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let sockPath = "\(dir)/app.sock"
            let convID = "01a29d8c-0000-70f0-a00e-1234567890ab"

            final class MockState: @unchecked Sendable {
                let lock = NSLock()
                var modelListCalls = 0
                var currentModel = "gpt-5.4"
                var currentEffort: String? = "high"
                var loadedIDs: [String] = []
                var threadReadID: String = ""
                var extraModelOnSecondFetch = false
                var stallNextConnection = false
                var stop = false
                var serverFD: Int32 = -1
            }

            let state = MockState()
            state.loadedIDs = [convID]
            state.threadReadID = convID

            let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            #expect(listenFD >= 0)
            var listenNoSig: Int32 = 1
            #expect(Darwin.setsockopt(listenFD, SOL_SOCKET, SO_NOSIGPIPE, &listenNoSig, socklen_t(MemoryLayout<Int32>.size)) == 0)
            state.serverFD = listenFD
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(sockPath.utf8CString)
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                raw.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
            }
            let bindRC = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            #expect(bindRC == 0)
            _ = Darwin.chmod(sockPath, 0o600)
            #expect(Darwin.listen(listenFD, 8) == 0)

            let serverTask = Task.detached {
                func readExact(_ fd: Int32, _ count: Int) -> Data? {
                    var out = Data()
                    var buf = [UInt8](repeating: 0, count: max(1, count))
                    while out.count < count {
                        let n = Darwin.read(fd, &buf, count - out.count)
                        if n <= 0 { return nil }
                        out.append(contentsOf: buf[0..<n])
                    }
                    return out
                }
                func sendFrame(_ fd: Int32, opcode: UInt8, payload: Data) {
                    var frame = Data([0x80 | opcode])
                    if payload.count < 126 {
                        frame.append(UInt8(payload.count))
                    } else {
                        frame.append(126)
                        frame.append(UInt8((payload.count >> 8) & 0xFF))
                        frame.append(UInt8(payload.count & 0xFF))
                    }
                    frame.append(payload)
                    frame.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var off = 0
                        while off < frame.count {
                            let n = Darwin.write(fd, base.advanced(by: off), frame.count - off)
                            if n <= 0 { break }
                            off += n
                        }
                    }
                }
                func recvFrame(_ fd: Int32) -> (opcode: UInt8, payload: Data)? {
                    guard let hdr = readExact(fd, 2) else { return nil }
                    let first = hdr[0]
                    let second = hdr[1]
                    var length = Int(second & 0x7F)
                    if length == 126 {
                        guard let ext = readExact(fd, 2) else { return nil }
                        length = (Int(ext[0]) << 8) | Int(ext[1])
                    }
                    let mask = (second & 0x80) != 0 ? readExact(fd, 4) : nil
                    guard let raw = length > 0 ? readExact(fd, length) : Data() else { return nil }
                    var payload = Data(count: raw.count)
                    if let mask {
                        for i in 0..<raw.count {
                            payload[i] = raw[i] ^ mask[i & 3]
                        }
                    } else {
                        payload = raw
                    }
                    return (first & 0x0F, payload)
                }

                while true {
                    let shouldStop = state.lock.withLock { state.stop }
                    if shouldStop { break }
                    var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
                    let prc = Darwin.poll(&pfd, 1, 50)
                    if prc <= 0 { continue }
                    let conn = Darwin.accept(listenFD, nil, nil)
                    if conn < 0 { continue }
                    var noSig: Int32 = 1
                    _ = Darwin.setsockopt(conn, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
                    defer { Darwin.close(conn) }

                    // HTTP Upgrade handshake
                    var req = Data()
                    var buf = [UInt8](repeating: 0, count: 4_096)
                    let delim = Data("\r\n\r\n".utf8)
                    while req.range(of: delim) == nil {
                        let n = Darwin.read(conn, &buf, buf.count)
                        if n <= 0 { break }
                        req.append(contentsOf: buf[0..<n])
                    }
                    guard req.range(of: delim) != nil,
                          let text = String(data: req, encoding: .utf8) else { continue }
                    var wsKey = ""
                    for line in text.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("sec-websocket-key:") {
                        wsKey = line.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)
                    }
                    let accept = Data(Insecure.SHA1.hash(data: Data((wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
                    let resp = Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8)
                    _ = resp.withUnsafeBytes { Darwin.write(conn, $0.baseAddress!, resp.count) }

                    let shouldStall = state.lock.withLock { state.stallNextConnection }
                    if shouldStall {
                        // Drain client frames and hold connection open until client cancels/closes.
                        var tmp = [UInt8](repeating: 0, count: 256)
                        while Darwin.read(conn, &tmp, tmp.count) > 0 {}
                        continue
                    }

                    while let frame = recvFrame(conn) {
                        if frame.opcode == 0x08 { break }
                        if frame.opcode == 0x0A { continue }
                        guard let msg = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                              let method = msg["method"] as? String else { continue }
                        guard let mid = msg["id"] as? Int else { continue }
                        let params = msg["params"] as? [String: Any] ?? [:]

                        if method == "initialize" {
                            // Exercise ping/pong + unsolicited notification before responding!
                            sendFrame(conn, opcode: 0x09, payload: Data("ping!".utf8))
                            _ = recvFrame(conn) // expect pong
                            let notif = try! JSONSerialization.data(withJSONObject: ["method": "status/heartbeat", "params": [:]])
                            sendFrame(conn, opcode: 0x01, payload: notif)
                            let reply = try! JSONSerialization.data(withJSONObject: ["id": mid, "result": ["serverInfo": ["name": "mock"]]])
                            sendFrame(conn, opcode: 0x01, payload: reply)
                        } else if method == "thread/loaded/list" {
                            let loaded = state.lock.withLock { state.loadedIDs }
                            let reply = try! JSONSerialization.data(withJSONObject: ["id": mid, "result": ["data": loaded]])
                            sendFrame(conn, opcode: 0x01, payload: reply)
                        } else if method == "model/list" {
                            let cursor = params["cursor"] as? String
                            if cursor == nil {
                                let (callNum, includeExtra) = state.lock.withLock { () -> (Int, Bool) in
                                    state.modelListCalls += 1
                                    return (state.modelListCalls, state.extraModelOnSecondFetch)
                                }
                                var page1: [[String: Any]] = [
                                    [
                                        "id": "gpt-5.4",
                                        "displayName": "GPT-5.4",
                                        "hidden": false,
                                        "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]],
                                        "defaultReasoningEffort": "high",
                                        "contextWindow": 272_000,
                                    ],
                                    ["id": "hidden-model", "hidden": true],
                                ]
                                if includeExtra, callNum >= 2 {
                                    page1.append([
                                        "id": "gpt-5.5",
                                        "displayName": "GPT-5.5",
                                        "hidden": false,
                                        "supportedReasoningEfforts": [["reasoningEffort": "high"]],
                                        "defaultReasoningEffort": "high",
                                    ])
                                }
                                let reply = try! JSONSerialization.data(withJSONObject: ["id": mid, "result": ["data": page1, "nextCursor": "p2"]])
                                sendFrame(conn, opcode: 0x01, payload: reply)
                            } else {
                                let page2: [[String: Any]] = [[
                                    "id": "gpt-5.4-mini",
                                    "displayName": "GPT-5.4 Mini",
                                    "hidden": false,
                                    "supportedReasoningEfforts": [["reasoningEffort": "medium"]],
                                    "defaultReasoningEffort": "medium",
                                ]]
                                let reply = try! JSONSerialization.data(withJSONObject: ["id": mid, "result": ["data": page2, "nextCursor": NSNull()]])
                                sendFrame(conn, opcode: 0x01, payload: reply)
                            }
                        } else if method == "thread/read" {
                            let (tid, curModel, curEffort) = state.lock.withLock { (state.threadReadID, state.currentModel, state.currentEffort) }
                            var threadObj: [String: Any] = ["id": tid, "model": curModel]
                            if let curEffort { threadObj["reasoningEffort"] = curEffort }
                            let reply = try! JSONSerialization.data(withJSONObject: ["id": mid, "result": ["thread": threadObj]])
                            sendFrame(conn, opcode: 0x01, payload: reply)
                        }
                    }
                }
                Darwin.close(listenFD)
            }
            defer {
                state.lock.withLock { state.stop = true }
                serverTask.cancel()
            }

            let caps = CodexNativeControlCapabilities(
                threadNameSet: true,
                threadSettingsUpdate: true,
                modelList: true,
                threadReadSettings: true
            )
            let selfPID = getpid()
            let binding = CodexNativeChatBinding(
                runtimeID: "r1",
                serverPID: selfPID,
                serverRuntimeID: "sr1",
                socketPath: sockPath,
                conversationID: convID,
                selectionState: .verified,
                hasHadConversation: true,
                selectionEpoch: 1,
                controlCapabilities: caps
            )

            // 1. Cold read: fetches paginated model/list (page 1 + page 2) + live thread selection.
            let first = try #require(try await CodexNativeSocketClient.readModels(
                binding: binding,
                processID: selfPID,
                conversationID: convID,
                timeout: 5.0,
                forceRefresh: false,
                verifyPeerPID: true
            ))
            #expect(first.models.map(\.id) == ["gpt-5.4", "gpt-5.4-mini"])
            #expect(first.models[0].contextWindowTokens == 272_000)
            #expect(first.selection == .init(model: "gpt-5.4", effort: "high"))
            #expect(first.allowsSwitchWhileWorking)
            #expect(state.lock.withLock { state.modelListCalls } == 1)

            // 2. Subsequent poll (`forceRefresh: false`) reuses per-server model/list cache
            // while still reading live `thread/read` selection (and filling missing effort with default).
            state.lock.withLock {
                state.currentModel = "gpt-5.4-mini"
                state.currentEffort = nil
                state.extraModelOnSecondFetch = true
            }
            let second = try #require(try await CodexNativeSocketClient.readModels(
                binding: binding,
                processID: selfPID,
                conversationID: convID,
                timeout: 5.0,
                forceRefresh: false,
                verifyPeerPID: true
            ))
            #expect(second.models.map(\.id) == ["gpt-5.4", "gpt-5.4-mini"])
            #expect(second.selection == .init(model: "gpt-5.4-mini", effort: "medium"))
            #expect(state.lock.withLock { state.modelListCalls } == 1)

            // 3. Explicit `forceRefresh: true` re-fetches `model/list` and picks up new model.
            let refreshed = try #require(try await CodexNativeSocketClient.readModels(
                binding: binding,
                processID: selfPID,
                conversationID: convID,
                timeout: 5.0,
                forceRefresh: true,
                verifyPeerPID: true
            ))
            #expect(refreshed.models.map(\.id) == ["gpt-5.4", "gpt-5.5", "gpt-5.4-mini"])
            #expect(state.lock.withLock { state.modelListCalls } == 2)

            // 4. Unloaded conversation throws AgentModelError (never returns nil).
            state.lock.withLock { state.loadedIDs = [] }
            await #expect(throws: AgentModelError.self) {
                _ = try await CodexNativeSocketClient.readModels(
                    binding: binding,
                    processID: selfPID,
                    conversationID: convID,
                    timeout: 5.0,
                    forceRefresh: false,
                    verifyPeerPID: true
                )
            }

            // 5. Wrong LOCAL_PEERPID rejects connection.
            state.lock.withLock { state.loadedIDs = [convID] }
            let wrongPeer = CodexNativeChatBinding(
                runtimeID: "r1",
                serverPID: selfPID + 99999,
                serverRuntimeID: "sr1",
                socketPath: sockPath,
                conversationID: convID,
                selectionState: .verified,
                hasHadConversation: true,
                selectionEpoch: 1,
                controlCapabilities: caps
            )
            await #expect(throws: AgentModelError.self) {
                _ = try await CodexNativeSocketClient.readModels(
                    binding: wrongPeer,
                    processID: selfPID,
                    conversationID: convID,
                    timeout: 5.0,
                    forceRefresh: false,
                    verifyPeerPID: true
                )
            }

            // 6. Task cancellation promptly unblocks a stalled socket read.
            state.lock.withLock { state.stallNextConnection = true }
            let cancelStart = ContinuousClock.now
            let stalledTask = Task {
                try await CodexNativeSocketClient.readModels(
                    binding: binding,
                    processID: selfPID,
                    conversationID: convID,
                    timeout: 10.0,
                    forceRefresh: false,
                    verifyPeerPID: true
                )
            }
            try await Task.sleep(for: .milliseconds(50))
            stalledTask.cancel()
            await #expect(throws: CancellationError.self) {
                _ = try await stalledTask.value
            }
            #expect(ContinuousClock.now - cancelStart < .seconds(2))

            state.lock.withLock { state.stop = true }
            await serverTask.value
        }

        @Test("R06: Concurrent SocketBox close and cancellation never shuts down a recycled file descriptor")
        func socketBoxCloseAndCancellationNeverShutsDownRecycledDescriptor() async {
            // Stress 200 concurrent iterations of closeIfOwned() + shutdownForCancellation()
            // alongside newly allocated Unix socketpairs that reuse released fd numbers.
            for _ in 0..<200 {
                var pairA: [Int32] = [-1, -1]
                guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pairA) == 0 else {
                    Issue.record("socketpair failed")
                    return
                }
                let box = CodexNativeSocketClient.SocketBox()
                #expect(box.install(pairA[0]))

                let closeTask = Task.detached {
                    box.closeIfOwned()
                    var pairB: [Int32] = [-1, -1]
                    guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pairB) == 0 else {
                        return false
                    }
                    defer {
                        Darwin.close(pairB[0])
                        Darwin.close(pairB[1])
                    }
                    var noSig: Int32 = 1
                    _ = Darwin.setsockopt(pairB[0], SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
                    _ = Darwin.setsockopt(pairB[1], SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
                    // Give concurrent cancelTask a chance to race against recycled fd in pairB.
                    var byte: UInt8 = 0x5A
                    let w = Darwin.write(pairB[0], &byte, 1)
                    var recvByte: UInt8 = 0
                    let r = Darwin.read(pairB[1], &recvByte, 1)
                    return w == 1 && r == 1 && recvByte == 0x5A
                }
                let cancelTask = Task.detached {
                    box.shutdownForCancellation()
                }
                let healthy = await closeTask.value
                await cancelTask.value
                Darwin.close(pairA[1])
                #expect(healthy)
            }
        }
    #endif
}

#if os(macOS)
    import CryptoKit
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import CtrlxSimulatorProtocol
    import Darwin
    import Foundation
    import os

    /// Direct POSIX `AF_UNIX` + RFC 6455 WebSocket reader for Codex's private
    /// native app-server control channel. Replaces per-poll `/usr/bin/python3 -I`
    /// subprocess launches (~224 ms) with sub-millisecond in-process RPCs while
    /// preserving identical `LOCAL_PEERPID`, process-identity, and frame bounds.
    enum CodexNativeSocketClient {
        private static let maxFrameBytes = 1_048_576
        private static let maxHandshakeBytes = 16_384
        private static let modelListTTL: Duration = .seconds(300)
        private static let maxCachedServers = 32

        private struct ServerCacheKey: Hashable, Sendable {
            let processID: Int32
            let runtimeID: String
            let serverPID: Int32
            let serverRuntimeID: String
            let socketPath: String
        }

        private struct CachedModels: Sendable {
            let models: [AgentModelOption]
            let updatedAt: ContinuousClock.Instant
        }

        private static let modelListCache = OSAllocatedUnfairLock<[ServerCacheKey: CachedModels]>(initialState: [:])

        static func clearModelListCacheForTesting() {
            modelListCache.withLock { $0.removeAll() }
        }

        static func readModels(
            processID: Int32,
            runtimeID: String,
            conversationID: String,
            timeout: TimeInterval,
            forceRefresh: Bool
        ) async throws -> AgentNativeModelState? {
            guard timeout >= 0.5 else {
                throw AgentModelError("Model controls timed out before reading native state.")
            }
            let binding: CodexNativeChatBinding
            switch loadBinding(processID: processID, runtimeID: runtimeID) {
            case let .loaded(value):
                binding = value
            case .missing:
                return nil
            case let .invalid(reason):
                throw AgentModelError(reason)
            }
            return try await readModels(
                binding: binding,
                processID: processID,
                conversationID: conversationID,
                timeout: timeout,
                forceRefresh: forceRefresh,
                verifyPeerPID: true
            )
        }

        static func readModels(
            binding: CodexNativeChatBinding,
            processID: Int32,
            conversationID: String,
            timeout: TimeInterval,
            forceRefresh: Bool,
            verifyPeerPID: Bool
        ) async throws -> AgentNativeModelState? {
            guard timeout >= 0.5 else {
                throw AgentModelError("Model controls timed out before reading native state.")
            }
            guard let caps = binding.controlCapabilities, caps.supportsNativeModelRead else {
                return nil
            }
            guard case let .verified(boundConversationID) = binding.identityState,
                  boundConversationID == conversationID else {
                throw AgentModelError("The active Codex conversation changed.")
            }

            let cacheKey = ServerCacheKey(
                processID: processID,
                runtimeID: binding.runtimeID,
                serverPID: binding.serverPID,
                serverRuntimeID: binding.serverRuntimeID,
                socketPath: binding.socketPath
            )
            let cachedModels: [AgentModelOption]? = forceRefresh ? nil : modelListCache.withLock { store in
                guard let entry = store[cacheKey], ContinuousClock.now - entry.updatedAt < modelListTTL else {
                    store.removeValue(forKey: cacheKey)
                    return nil
                }
                return entry.models
            }

            let fdBox = SocketBox()
            return try await withTaskCancellationHandler {
                try await Task.detached(priority: .userInitiated) {
                    try performReadModels(
                        binding: binding,
                        caps: caps,
                        conversationID: conversationID,
                        timeout: timeout,
                        cachedModels: cachedModels,
                        cacheKey: cacheKey,
                        verifyPeerPID: verifyPeerPID,
                        fdBox: fdBox
                    )
                }.value
            } onCancel: {
                fdBox.shutdownForCancellation()
            }
        }

        // MARK: - Private Binding Verification

        private enum BindingLoadResult {
            case loaded(CodexNativeChatBinding)
            case missing
            case invalid(String)
        }

        private static func loadBinding(processID: Int32, runtimeID: String) -> BindingLoadResult {
            let directory = "/tmp/ctrlx-native-chat-\(getuid())"
            var dirStat = stat()
            if lstat(directory, &dirStat) != 0 {
                return errno == ENOENT ? .missing : .invalid("The native Chat endpoint is unavailable.")
            }
            guard dirStat.st_mode & S_IFMT == S_IFDIR, dirStat.st_uid == getuid(), dirStat.st_mode & 0o077 == 0 else {
                return .invalid("The native Chat endpoint is not private.")
            }
            let recordPath = "\(directory)/\(processID).json"
            var fileStat = stat()
            if lstat(recordPath, &fileStat) != 0 {
                return errno == ENOENT ? .missing : .invalid("The native Chat endpoint is unavailable.")
            }
            guard let record = AgentNativeProcessRecord.read(directory: directory, processID: processID, runtimeID: runtimeID),
                  let binding = try? JSONDecoder().decode(CodexNativeChatBinding.self, from: record.data) else {
                return .invalid("The Codex instance changed. Refresh before sending.")
            }
            let parentDir = URL(fileURLWithPath: binding.socketPath).deletingLastPathComponent().path
            var parentStat = stat()
            guard lstat(parentDir, &parentStat) == 0,
                  parentStat.st_mode & S_IFMT == S_IFDIR,
                  parentStat.st_uid == getuid(),
                  parentStat.st_mode & 0o077 == 0 else {
                return .invalid("The native Chat endpoint is not private.")
            }
            var sockStat = stat()
            guard lstat(binding.socketPath, &sockStat) == 0,
                  sockStat.st_mode & S_IFMT == S_IFSOCK,
                  sockStat.st_uid == getuid(),
                  sockStat.st_mode & 0o077 == 0 else {
                return .invalid("The native Chat endpoint is not private.")
            }
            return .loaded(binding)
        }

        // MARK: - Socket Lifecycle Box

        /// Coordinates `shutdown(SHUT_RDWR)` on cancellation with `close()` under
        /// one lock (R06) so a recycled file descriptor can never be shut down by
        /// a stale cancellation handler after `close()` returns the fd to the OS.
        final class SocketBox: @unchecked Sendable {
            private let state = OSAllocatedUnfairLock<(fd: Int32?, cancelled: Bool)>(initialState: (nil, false))

            func install(_ fd: Int32) -> Bool {
                state.withLock { current in
                    if current.cancelled {
                        return false
                    }
                    current.fd = fd
                    return true
                }
            }

            func closeIfOwned() {
                state.withLock { current in
                    guard let fd = current.fd else { return }
                    current.fd = nil
                    Darwin.close(fd)
                }
            }

            func shutdownForCancellation() {
                state.withLock { current in
                    current.cancelled = true
                    if let fd = current.fd {
                        _ = Darwin.shutdown(fd, SHUT_RDWR)
                    }
                }
            }

            var isCancelled: Bool {
                state.withLock { $0.cancelled }
            }
        }

        // MARK: - Synchronous Socket Execution

        private static func performReadModels(
            binding: CodexNativeChatBinding,
            caps: CodexNativeControlCapabilities,
            conversationID: String,
            timeout: TimeInterval,
            cachedModels: [AgentModelOption]?,
            cacheKey: ServerCacheKey,
            verifyPeerPID: Bool,
            fdBox: SocketBox
        ) throws -> AgentNativeModelState? {
            if fdBox.isCancelled || Task.isCancelled {
                throw CancellationError()
            }
            let deadline = ContinuousClock.now + .milliseconds(Int64(max(500, timeout * 1_000)))
            let ws = try UnixWebSocket(
                path: binding.socketPath,
                expectedPID: verifyPeerPID ? binding.serverPID : nil,
                deadline: deadline,
                fdBox: fdBox
            )
            defer { ws.close() }

            // 1. Initialize handshake.
            _ = try ws.request(
                id: 1,
                method: "initialize",
                params: [
                    "clientInfo": ["name": "codex-backend", "version": "1"],
                    "capabilities": ["experimentalApi": true, "requiredHumanApproval": false],
                ],
                deadline: deadline
            )
            try ws.sendJSON(["method": "initialized"], deadline: deadline)

            // 2. Verify conversation is still loaded in this Codex instance.
            let loaded = try ws.request(id: 2, method: "thread/loaded/list", params: [:], deadline: deadline)
            let loadedIDs = (loaded["data"] as? [Any])?.compactMap { $0 as? String } ?? []
            guard loadedIDs.contains(conversationID) else {
                throw AgentModelError("The conversation is no longer loaded in this Codex instance.")
            }

            // 3. Reuse server-scoped `model/list` when fresh; otherwise fetch all pages.
            var requestID = 3
            let models: [AgentModelOption]
            if let cachedModels, !cachedModels.isEmpty {
                models = cachedModels
            } else {
                var rawModels: [[String: Any]] = []
                var cursor: String?
                for _ in 0..<10 {
                    var params: [String: Any] = ["includeHidden": false, "limit": 100]
                    if let cursor {
                        params["cursor"] = cursor
                    }
                    let page = try ws.request(id: requestID, method: "model/list", params: params, deadline: deadline)
                    requestID += 1
                    if let items = page["data"] as? [[String: Any]] {
                        rawModels.append(contentsOf: items)
                    }
                    let nextCursor = page["nextCursor"] as? String
                    if nextCursor == nil || nextCursor?.isEmpty == true || rawModels.count >= 200 {
                        break
                    }
                    cursor = nextCursor
                }
                let parsed = parseNativeModels(rawModels)
                guard !parsed.isEmpty else {
                    return nil
                }
                models = parsed
                let now = ContinuousClock.now
                modelListCache.withLock { store in
                    if store.count >= maxCachedServers {
                        store = store.filter { now - $0.value.updatedAt < modelListTTL }
                        if store.count >= maxCachedServers,
                           let oldest = store.min(by: { $0.value.updatedAt < $1.value.updatedAt })?.key {
                            store.removeValue(forKey: oldest)
                        }
                    }
                    store[cacheKey] = CachedModels(models: parsed, updatedAt: now)
                }
            }

            // 4. Read live thread selection (model + reasoningEffort).
            let threadEnvelope = try ws.request(
                id: requestID,
                method: "thread/read",
                params: ["threadId": conversationID, "includeTurns": false],
                deadline: deadline
            )
            let thread = threadEnvelope["thread"] as? [String: Any] ?? [:]
            guard thread["id"] as? String == conversationID else {
                throw AgentModelError("The active Codex conversation changed.")
            }
            var selection: AgentModelSelection?
            if let currentModel = thread["model"] as? String, !currentModel.isEmpty {
                var currentEffort = thread["reasoningEffort"] as? String
                if currentEffort == nil || currentEffort?.isEmpty == true {
                    currentEffort = models.first(where: { $0.id == currentModel })?.defaultEffort
                }
                selection = AgentModelSelection(model: currentModel, effort: currentEffort)
            }
            return AgentNativeModelState(
                models: models,
                selection: selection,
                conversationID: conversationID,
                allowsSwitchWhileWorking: caps.threadSettingsUpdate
            )
        }

        // MARK: - Model Catalog Parsing (Parity with `native_chat.py._parse_native_models`)

        static func parseNativeModels(_ items: [[String: Any]]) -> [AgentModelOption] {
            var models: [AgentModelOption] = []
            var seen: Set<String> = []
            for item in items {
                if (item["hidden"] as? Bool) == true {
                    continue
                }
                let rawModel = (item["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let rawID = (item["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                guard let modelID = rawModel ?? rawID, seen.insert(modelID).inserted else {
                    continue
                }
                let displayName = (item["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? modelID
                var efforts: [String] = []
                if let entries = item["supportedReasoningEfforts"] as? [[String: Any]] {
                    for entry in entries {
                        if let effort = entry["reasoningEffort"] as? String, !effort.isEmpty {
                            efforts.append(effort)
                        }
                    }
                }
                var defaultEffort = (item["defaultReasoningEffort"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                if defaultEffort == nil {
                    defaultEffort = efforts.first
                }
                let contextWindow: Int? = if let raw = item["contextWindow"] as? Int, raw > 0 {
                    raw
                } else {
                    nil
                }
                models.append(AgentModelOption(
                    id: modelID,
                    name: displayName,
                    efforts: efforts,
                    defaultEffort: defaultEffort,
                    contextWindowTokens: contextWindow
                ))
            }
            return models
        }

        // MARK: - Bounded RFC 6455 Unix-Socket WebSocket

        private final class UnixWebSocket {
            private let fd: Int32
            private let fdBox: SocketBox
            private var buffer = Data()

            init(path: String, expectedPID: Int32?, deadline: ContinuousClock.Instant, fdBox: SocketBox) throws {
                self.fdBox = fdBox
                let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
                guard sock >= 0 else {
                    throw AgentModelError("Could not open Codex native control socket.")
                }
                var noSigPipe: Int32 = 1
                guard Darwin.setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                    Darwin.close(sock)
                    throw AgentModelError("Could not configure Codex native control socket.")
                }
                guard fdBox.install(sock) else {
                    Darwin.close(sock)
                    throw CancellationError()
                }
                self.fd = sock

                do {
                    try connectSocket(fd: sock, path: path, deadline: deadline)
                    if let expectedPID {
                        var peerPID: pid_t = 0
                        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
                        // Darwin SOL_LOCAL (0) / LOCAL_PEERPID (2) authenticates the server process.
                        guard Darwin.getsockopt(sock, 0, 2, &peerPID, &pidLen) == 0, peerPID == expectedPID else {
                            throw AgentModelError("The native Chat server changed.")
                        }
                    }
                    try performHandshake(deadline: deadline)
                } catch {
                    close()
                    throw error
                }
            }

            func close() {
                fdBox.closeIfOwned()
            }

            private func connectSocket(fd: Int32, path: String, deadline: ContinuousClock.Instant) throws {
                var addr = sockaddr_un()
                addr.sun_family = sa_family_t(AF_UNIX)
                let pathBytes = Array(path.utf8CString)
                guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
                    throw AgentModelError("Invalid Codex native control socket path.")
                }
                withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                    raw.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
                }
                let flags = Darwin.fcntl(fd, F_GETFL, 0)
                guard flags >= 0, Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                    throw AgentModelError("Could not configure Codex native control socket.")
                }
                let connectRC = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                if connectRC != 0 {
                    let err = errno
                    guard err == EINPROGRESS || err == EINTR else {
                        throw AgentModelError("Could not connect to Codex native control socket.")
                    }
                    try waitReady(events: Int16(POLLOUT), deadline: deadline)
                    var soErr: Int32 = 0
                    var len = socklen_t(MemoryLayout<Int32>.size)
                    guard Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0, soErr == 0 else {
                        throw AgentModelError("Could not connect to Codex native control socket.")
                    }
                }
            }

            private func performHandshake(deadline: ContinuousClock.Instant) throws {
                var rng = SystemRandomNumberGenerator()
                var rawKey = [UInt8](repeating: 0, count: 16)
                for i in 0..<16 {
                    rawKey[i] = UInt8.random(in: 0...255, using: &rng)
                }
                let key = Data(rawKey).base64EncodedString()
                let request = "GET / HTTP/1.1\r\n"
                    + "Host: localhost\r\n"
                    + "Upgrade: websocket\r\n"
                    + "Connection: Upgrade\r\n"
                    + "Sec-WebSocket-Version: 13\r\n"
                    + "Sec-WebSocket-Key: \(key)\r\n\r\n"
                try writeAll(Data(request.utf8), deadline: deadline)

                let delimiter = Data("\r\n\r\n".utf8)
                var chunk = [UInt8](repeating: 0, count: 4_096)
                var headerRange: Range<Data.Index>?
                while headerRange == nil {
                    let n = try readSome(into: &chunk, deadline: deadline)
                    buffer.append(contentsOf: chunk[0..<n])
                    if let found = buffer.range(of: delimiter) {
                        headerRange = found
                        break
                    }
                    if buffer.count > CodexNativeSocketClient.maxHandshakeBytes {
                        throw AgentModelError("Invalid native Chat handshake.")
                    }
                }
                guard let headerRange else {
                    throw AgentModelError("Invalid native Chat handshake.")
                }
                let headerData = buffer[..<headerRange.lowerBound]
                buffer = Data(buffer[headerRange.upperBound...])
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    throw AgentModelError("Invalid native Chat handshake.")
                }
                let lines = headerText.components(separatedBy: "\r\n")
                guard let statusLine = lines.first, statusLine.contains(" 101 ") else {
                    throw AgentModelError("Native Chat handshake was rejected.")
                }
                var acceptValue: String?
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        if name == "sec-websocket-accept" {
                            acceptValue = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                            break
                        }
                    }
                }
                let expectedDigest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
                let expectedAccept = Data(expectedDigest).base64EncodedString()
                guard acceptValue == expectedAccept else {
                    throw AgentModelError("Native Chat handshake was rejected.")
                }
            }

            func sendJSON(_ object: [String: Any], deadline: ContinuousClock.Instant) throws {
                let data = try JSONSerialization.data(withJSONObject: object, options: [])
                try sendFrame(opcode: 0x01, payload: data, deadline: deadline)
            }

            func request(
                id: Int,
                method: String,
                params: [String: Any],
                deadline: ContinuousClock.Instant
            ) throws -> [String: Any] {
                try sendJSON(["id": id, "method": method, "params": params], deadline: deadline)
                while true {
                    let message = try receiveJSON(deadline: deadline)
                    let msgID: Int? = if let intVal = message["id"] as? Int {
                        intVal
                    } else if let numVal = message["id"] as? NSNumber, CFGetTypeID(numVal) != CFBooleanGetTypeID() {
                        numVal.intValue
                    } else {
                        nil
                    }
                    if msgID == id, message["method"] == nil {
                        if let errorObj = message["error"] as? [String: Any] {
                            let msg = (errorObj["message"] as? String) ?? "Native Chat request was rejected."
                            throw AgentModelError(msg)
                        }
                        if let result = message["result"] as? [String: Any] {
                            return result
                        }
                        throw AgentModelError("Codex native model inspection returned an invalid response.")
                    }
                }
            }

            private func sendFrame(opcode: UInt8, payload: Data, deadline: ContinuousClock.Instant) throws {
                guard payload.count <= CodexNativeSocketClient.maxFrameBytes else {
                    throw AgentModelError("Native Chat request exceeds the transport limit.")
                }
                var frame = Data()
                frame.reserveCapacity(14 + payload.count)
                frame.append(0x80 | opcode)
                let size = payload.count
                if size < 126 {
                    frame.append(0x80 | UInt8(size))
                } else if size <= 65_535 {
                    frame.append(0x80 | 126)
                    frame.append(UInt8((size >> 8) & 0xFF))
                    frame.append(UInt8(size & 0xFF))
                } else {
                    frame.append(0x80 | 127)
                    let u64 = UInt64(size)
                    for shift in stride(from: 56, through: 0, by: -8) {
                        frame.append(UInt8((u64 >> shift) & 0xFF))
                    }
                }
                var rng = SystemRandomNumberGenerator()
                let mask: [UInt8] = [
                    UInt8.random(in: 0...255, using: &rng),
                    UInt8.random(in: 0...255, using: &rng),
                    UInt8.random(in: 0...255, using: &rng),
                    UInt8.random(in: 0...255, using: &rng),
                ]
                frame.append(contentsOf: mask)
                for (index, byte) in payload.enumerated() {
                    frame.append(byte ^ mask[index & 3])
                }
                try writeAll(frame, deadline: deadline)
            }

            private func receiveJSON(deadline: ContinuousClock.Instant) throws -> [String: Any] {
                var assembled = Data()
                while true {
                    let header = try readExact(2, deadline: deadline)
                    let first = header[header.startIndex]
                    let second = header[header.index(after: header.startIndex)]
                    var size = Int(second & 0x7F)
                    if size == 126 {
                        let ext = try readExact(2, deadline: deadline)
                        size = (Int(ext[ext.startIndex]) << 8) | Int(ext[ext.index(after: ext.startIndex)])
                    } else if size == 127 {
                        let ext = try readExact(8, deadline: deadline)
                        var u64: UInt64 = 0
                        for byte in ext {
                            u64 = (u64 << 8) | UInt64(byte)
                        }
                        guard u64 <= UInt64(CodexNativeSocketClient.maxFrameBytes) else {
                            throw AgentModelError("Invalid native Chat frame.")
                        }
                        size = Int(u64)
                    }
                    guard (second & 0x80) == 0,
                          (first & 0x70) == 0,
                          size <= CodexNativeSocketClient.maxFrameBytes,
                          assembled.count + size <= CodexNativeSocketClient.maxFrameBytes else {
                        throw AgentModelError("Invalid native Chat frame.")
                    }
                    let payload = size > 0 ? try readExact(size, deadline: deadline) : Data()
                    let opcode = first & 0x0F
                    if opcode == 0x08 {
                        throw AgentModelError("The native Chat connection closed.")
                    }
                    if opcode == 0x09 {
                        try sendFrame(opcode: 0x0A, payload: payload, deadline: deadline)
                        continue
                    }
                    if opcode == 0x0A {
                        continue
                    }
                    guard opcode == 0x00 || opcode == 0x01 else {
                        throw AgentModelError("Unsupported native Chat frame.")
                    }
                    assembled.append(payload)
                    if (first & 0x80) != 0 {
                        guard let obj = try JSONSerialization.jsonObject(with: assembled) as? [String: Any] else {
                            throw AgentModelError("Invalid native Chat JSON frame.")
                        }
                        return obj
                    }
                }
            }

            private func readExact(_ count: Int, deadline: ContinuousClock.Instant) throws -> Data {
                var chunk = [UInt8](repeating: 0, count: min(65_536, max(4_096, count)))
                while buffer.count < count {
                    let n = try readSome(into: &chunk, deadline: deadline)
                    buffer.append(contentsOf: chunk[0..<n])
                }
                let slice = Data(buffer.prefix(count))
                buffer.removeFirst(count)
                return slice
            }

            private func readSome(into chunk: inout [UInt8], deadline: ContinuousClock.Instant) throws -> Int {
                while true {
                    try waitReady(events: Int16(POLLIN), deadline: deadline)
                    let n = Darwin.read(fd, &chunk, chunk.count)
                    if n > 0 {
                        return n
                    }
                    if n == 0 {
                        if fdBox.isCancelled || Task.isCancelled {
                            throw CancellationError()
                        }
                        throw AgentModelError("The native Chat connection closed.")
                    }
                    let err = errno
                    if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                        continue
                    }
                    if fdBox.isCancelled || Task.isCancelled {
                        throw CancellationError()
                    }
                    throw AgentModelError("Codex native control socket read failed.")
                }
            }

            private func writeAll(_ data: Data, deadline: ContinuousClock.Instant) throws {
                try data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var offset = 0
                    while offset < data.count {
                        try waitReady(events: Int16(POLLOUT), deadline: deadline)
                        let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                        if n > 0 {
                            offset += n
                            continue
                        }
                        let err = errno
                        if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                            continue
                        }
                        if fdBox.isCancelled || Task.isCancelled {
                            throw CancellationError()
                        }
                        throw AgentModelError("Codex native control socket write failed.")
                    }
                }
            }

            private func waitReady(events: Int16, deadline: ContinuousClock.Instant) throws {
                while true {
                    if fdBox.isCancelled || Task.isCancelled {
                        throw CancellationError()
                    }
                    let remaining = deadline - ContinuousClock.now
                    let ms = remainingMilliseconds(remaining)
                    if ms <= 0 {
                        throw AgentModelError("Native Chat response timed out.")
                    }
                    var pfd = pollfd(fd: fd, events: events, revents: 0)
                    let rc = Darwin.poll(&pfd, 1, Int32(min(ms, 60_000)))
                    if rc > 0 {
                        if fdBox.isCancelled || Task.isCancelled {
                            throw CancellationError()
                        }
                        if (pfd.revents & Int16(POLLNVAL)) != 0 {
                            throw AgentModelError("The native Chat connection closed.")
                        }
                        return
                    }
                    if rc == 0 {
                        throw AgentModelError("Native Chat response timed out.")
                    }
                    if errno == EINTR {
                        continue
                    }
                    throw AgentModelError("Codex native control socket poll failed.")
                }
            }

            private func remainingMilliseconds(_ duration: Duration) -> Int64 {
                let c = duration.components
                let secs = c.seconds
                let ms = c.attoseconds / 1_000_000_000_000_000
                if secs < 0 || (secs == 0 && ms <= 0) {
                    return 0
                }
                return secs * 1_000 + ms
            }
        }
    }
#endif

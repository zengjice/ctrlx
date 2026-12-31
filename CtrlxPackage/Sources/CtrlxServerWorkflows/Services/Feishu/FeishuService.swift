#if os(macOS)
    import CtrlxServerCore
    import CryptoKit
    import CtrlxEncryption
    import CtrlxNetworking
    import Dependencies
    import Foundation
    import Observation

    package struct FeishuReply: Sendable {
        package var text: String
        package var terminal: Bool

        package init(text: String, terminal: Bool) {
            self.text = text
            self.terminal = terminal
        }

        package func displayText(for request: FeishuRequest, at now: Date) -> String {
            guard request.instance != nil, !request.rejected, let start = request.timingStartedAt else { return text }
            // Older completed mappings have no recorded end time. Do not invent one on query.
            guard !terminal || request.observedCompletionAt != nil else { return text }
            let end = terminal ? request.observedCompletionAt ?? now : now
            let seconds = Int(max(0, end.timeIntervalSince(start)))
            let duration: String
            if seconds >= 3_600 {
                duration = "\(seconds / 3_600) 小时 \(seconds / 60 % 60) 分 \(seconds % 60) 秒"
            } else if seconds >= 60 {
                duration = "\(seconds / 60) 分 \(seconds % 60) 秒"
            } else {
                duration = "\(seconds) 秒"
            }
            let timing = (terminal ? "等待耗时 " : "已用时 ") + duration
            if let newline = text.firstIndex(of: "\n") {
                return String(text[..<newline]) + "\n" + timing + String(text[newline...])
            }
            return text + "\n" + timing
        }
    }

    @MainActor
    package struct FeishuOrbieClient {
        package var snapshot: () async throws -> OrbieChatSnapshot
        package var send: (ManageOrbieChat) async throws -> OrbieChatResponse
        package var read: (FeishuRequest) async throws -> FeishuReply
        package var stop: (FeishuRequest) async throws -> Void
        package var changes: () async -> AsyncStream<Void> = { AsyncStream { $0.finish() } }

        package init(
            snapshot: @escaping () async throws -> OrbieChatSnapshot,
            send: @escaping (ManageOrbieChat) async throws -> OrbieChatResponse,
            read: @escaping (FeishuRequest) async throws -> FeishuReply,
            stop: @escaping (FeishuRequest) async throws -> Void,
            changes: @escaping () async -> AsyncStream<Void> = { AsyncStream { $0.finish() } }
        ) {
            self.snapshot = snapshot
            self.send = send
            self.read = read
            self.stop = stop
            self.changes = changes
        }
    }

    @MainActor @Observable
    final package class FeishuService {
        package private(set) var state = FeishuState()
        package private(set) var status = "Disconnected"
        package private(set) var issue: String?
        package private(set) var pairingCode: String?
        package private(set) var candidate: FeishuInbound?
        package private(set) var registrationURL: URL?
        package private(set) var registrationExpiry: Date?
        package private(set) var isConfiguring = false

        @ObservationIgnored private let hostID: UUID
        @ObservationIgnored private let store: FeishuStore
        @ObservationIgnored private let orbie: FeishuOrbieClient
        @ObservationIgnored private let channel: FeishuChannelClient
        @ObservationIgnored private let secrets: SecretsService
        @ObservationIgnored private let secretAccount: String
        @ObservationIgnored private let now: @Sendable () -> Date
        @ObservationIgnored private var credentials: FeishuCredentials?
        @ObservationIgnored private var connection = UUID()
        @ObservationIgnored private var isConnected = false
        @ObservationIgnored private var connectedSince = Date()
        @ObservationIgnored private var pairExpiry = Date.distantPast
        @ObservationIgnored private var pairAttempts = 0
        @ObservationIgnored private var events: Task<Void, Never>?
        @ObservationIgnored private var monitor: Task<Void, Never>?
        @ObservationIgnored private var observer: Task<Void, Never>?
        @ObservationIgnored private var deliveries: [UUID: (revision: Int, digest: String, terminal: Bool)] = [:]
        @ObservationIgnored private var processing = Set<String>()
        @ObservationIgnored private var refreshing = false
        @ObservationIgnored private var recovery: Task<Void, Never>?
        @ObservationIgnored private var restartAttempts = 0
        @ObservationIgnored private var isShutdown = false

        package init(hostID: UUID, file: URL, orbie: FeishuOrbieClient, channel: FeishuChannelClient? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
            self.hostID = hostID
            self.store = FeishuStore(file: file)
            self.orbie = orbie
            self.now = now
            @Dependency(FeishuChannelClient.self) var liveChannel
            @Dependency(SecretsService.self) var secrets
            self.channel = channel ?? liveChannel
            self.secrets = secrets
            self.secretAccount = "feishu-channel-" + Self.digest(file.path)
        }

        package func start() async {
            do {
                state = try await store.load()
                if let raw = try await secrets.loadSecret(secretAccount) {
                    credentials = try JSONDecoder().decode(FeishuCredentials.self, from: Data(raw.utf8))
                }
                if let binding = state.binding {
                    guard binding.hostID == hostID, binding.appID == credentials?.appID else { throw FeishuError.invalidState }
                }
                if removeExpiredRequests() {
                    try await store.save(state)
                }
                if state.enabled {
                    await reconnect()
                }
            } catch { issue = "Could not load Feishu settings. Reconnect or unlink this application." }
        }

        package func configure(appID: String, secret: String) async {
            guard !isConfiguring else { return }
            isConfiguring = true
            defer { isConfiguring = false }
            do {
                guard appID.hasPrefix("cli_"), !secret.isEmpty else { throw FeishuError.invalidState }
                await disconnect()
                try await saveCredentials(.init(appID: appID, appSecret: secret))
                state = FeishuState()
                state.enabled = true
                try await store.save(state)
                await openConnection()
            } catch { issue = "Could not save the Feishu application. Check the App ID and Keychain access." }
        }

        package func register() async {
            guard !isConfiguring else { return }
            isConfiguring = true
            defer { isConfiguring = false }
            await disconnect()
            do {
                try await launch()
                try await channel.send(.init(type: "register", generation: connection))
                status = "Waiting for Feishu authorization"
            } catch { issue = error.localizedDescription }
        }

        package func reconnect() async {
            guard !isConfiguring else { return }
            isConfiguring = true
            defer { isConfiguring = false }
            restartAttempts = 0
            await disconnect()
            state.enabled = true
            do { try await store.save(state)
                await openConnection()
            } catch { issue = "Could not save the Feishu connection state." }
        }

        package func disable() async {
            guard !isConfiguring else { return }
            isConfiguring = true
            defer { isConfiguring = false }
            state.enabled = false
            for index in state.requests.indices {
                state.requests[index].automaticDeliveryCancelled = true
            }
            await disconnect()
            do { try await store.save(state) }
            catch { issue = "Could not save the disabled state. Check disk space." }
        }

        package func unlink() async {
            guard !isConfiguring else { return }
            isConfiguring = true
            defer { isConfiguring = false }
            state = FeishuState()
            await disconnect()
            do {
                try await store.save(state)
                try await secrets.deleteSecret(secretAccount)
                credentials = nil
                issue = nil
            } catch { issue = "Disconnected. Could not remove all saved Feishu settings." }
        }

        package func confirmPairing() async {
            guard !isConfiguring, let candidate, pairingCode != nil, Date() < pairExpiry, let credentials else { return }
            isConfiguring = true
            defer { isConfiguring = false }
            state.binding = FeishuBinding(hostID: hostID, appID: credentials.appID, ownerID: candidate.senderId, chatID: candidate.chatId, since: Date())
            state.requests = []
            do {
                try await store.save(state)
                await disconnect()
                await openConnection()
            } catch {
                state.binding = nil
                issue = "Could not save the account binding. No messages will be submitted."
            }
        }

        package func shutdown() async {
            isShutdown = true
            await disconnect()
        }

        private func saveCredentials(_ value: FeishuCredentials) async throws {
            let raw = try String(decoding: JSONEncoder().encode(value), as: UTF8.self)
            try await secrets.storeSecret(raw, secretAccount)
            credentials = value
        }

        private func launch() async throws {
            guard !isShutdown else { throw FeishuError.invalidState }
            issue = nil
            isConnected = false
            connection = UUID()
            connectedSince = Date()
            let stream = try await channel.start()
            guard !isShutdown else { await channel.stop()
                throw FeishuError.invalidState
            }
            let generation = connection
            events = Task { [weak self] in
                do {
                    for try await event in stream {
                        guard !Task.isCancelled, let self, self.connection == generation else { return }
                        await self.receive(event)
                    }
                    throw FeishuError.transport
                } catch {
                    guard !Task.isCancelled, let self, self.connection == generation else { return }
                    self.isConnected = false
                    self.status = "Disconnected"
                    self.issue = "The Feishu process stopped. Reconnect to resume delivery."
                    self.scheduleRestart()
                }
            }
        }

        private func openConnection() async {
            guard !isShutdown else { return }
            guard let credentials else { issue = "Connect a Feishu application first."
                return
            }
            if let binding = state.binding, binding.hostID != hostID || binding.appID != credentials.appID {
                issue = FeishuError.invalidState.localizedDescription
                return
            }
            do {
                try await launch()
                if state.binding == nil {
                    pairingCode = UUID().uuidString.replacingOccurrences(of: "-", with: "")
                    pairExpiry = Date().addingTimeInterval(300)
                    pairAttempts = 0
                }
                status = "Connecting"
                try await channel.send(.init(type: "connect", generation: connection, appID: credentials.appID, appSecret: credentials.appSecret, ownerID: state.binding?.ownerID, chatID: state.binding?.chatID))
            } catch { issue = error.localizedDescription
                isConnected = false
                status = "Disconnected"
                scheduleRestart()
            }
        }

        private func startMonitoring() {
            if monitor == nil {
                monitor = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(3)) } catch { return }
                        await self?.refresh()
                    }
                }
            }
            if observer == nil {
                observer = Task { [weak self, orbie] in
                    for await _ in await orbie.changes() {
                        guard !Task.isCancelled else { return }
                        await self?.refresh()
                    }
                }
            }
        }

        private func scheduleRestart() {
            guard !isShutdown, state.enabled, recovery == nil, restartAttempts < 3, state.binding != nil else { return }
            restartAttempts += 1
            let delay = restartAttempts * 2
            recovery = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                recovery = nil
                guard state.enabled, !isConfiguring else { return }
                isConfiguring = true
                defer { isConfiguring = false }
                await disconnect()
                await openConnection()
            }
        }

        private func disconnect() async {
            isConnected = false
            connection = UUID()
            events?.cancel()
            monitor?.cancel()
            observer?.cancel()
            recovery?.cancel()
            recovery = nil
            events = nil
            monitor = nil
            observer = nil
            deliveries.removeAll()
            pairingCode = nil
            candidate = nil
            registrationURL = nil
            registrationExpiry = nil
            status = "Disconnected"
            await channel.stop()
        }

        package func receive(_ event: FeishuEvent) async {
            guard event.version == 1, event.generation == connection else { return }
            switch event.type {
            case "qr":
                guard let url = event.url, url.scheme == "https", let ttl = event.expiresIn, ttl > 0 else { return }
                registrationURL = url
                registrationExpiry = Date().addingTimeInterval(min(ttl, 600))
            case "registered":
                guard let appID = event.appID, let secret = event.appSecret else { return }
                await configure(appID: appID, secret: secret)
            case "connection":
                switch event.status {
                case "connected":
                    isConnected = true
                    status = state.binding == nil ? "Connected · account not bound" : "Connected"
                    startMonitoring()
                    await refresh()
                case "reconnecting":
                    isConnected = false
                    status = "Reconnecting"
                default: status = "Connection needs attention"
                    issue = "Check Feishu app permissions and reconnect."
                }
            case "inbound":
                if let inbound = event.inbound {
                    await accept(inbound)
                }
            case "deliveryResult":
                guard
                    let id = event.deliveryID, let pending = deliveries[id], event.revision == pending.revision,
                    let index = state.requests.firstIndex(where: { $0.id == id }) else { return }
                deliveries[id] = nil
                if event.status == "ok" {
                    state.requests[index].cardID = event.cardID ?? state.requests[index].cardID
                    state.requests[index].deliveryUnknown = false
                    state.requests[index].deliveredDigest = pending.digest
                    state.requests[index].terminal = pending.terminal
                    state.requests[index].textOnly = event.textOnly ?? state.requests[index].textOnly
                    state.requests[index].nextAttemptAt = nil
                    state.requests[index].deliveryFailures = nil
                } else {
                    let limited = event.status == "rate_limited"
                    state.requests[index].deliveryUnknown = !limited && event.deliveryKind != .cardUpdate
                    state.requests[index].textOnly = event.textOnly ?? state.requests[index].textOnly
                    let failures = min((state.requests[index].deliveryFailures ?? 0) + 1, 8)
                    state.requests[index].deliveryFailures = failures
                    let backoff = min(pow(2, Double(failures)), 300)
                    let retryAfter = event.retryAfter.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0
                    state.requests[index].nextAttemptAt = now().addingTimeInterval(max(backoff, retryAfter))
                    issue = "A reply could not be confirmed in Feishu. Use /status in the bound chat."
                }
                await persistOrDisable()
            default: break
            }
        }

        private func valid(_ message: FeishuInbound) -> Bool {
            let now = Date().timeIntervalSince1970, created = message.createTime / 1_000
            return message.chatType == "p2p" && message.senderType == "user" && message.senderId.hasPrefix("ou_")
                && message.chatId.hasPrefix("oc_") && message.messageId.hasPrefix("om_")
                && created >= max(connectedSince.timeIntervalSince1970, state.binding?.since.timeIntervalSince1970 ?? 0)
                && created <= now + 30 && created >= now - 300
        }

        private func accept(_ message: FeishuInbound) async {
            guard state.enabled, valid(message) else { return }
            guard let binding = state.binding else {
                if
                    pairAttempts < 10, let code = pairingCode, Date() < pairExpiry,
                    message.rawContentType == "text", !message.hasResources {
                    pairAttempts += 1
                    if message.text == "/pair " + code {
                        candidate = message
                    }
                }
                return
            }
            guard
                binding.hostID == hostID, binding.appID == credentials?.appID,
                message.senderId == binding.ownerID, message.chatId == binding.chatID,
                !processing.contains(message.messageId) else { return }
            processing.insert(message.messageId)
            defer { processing.remove(message.messageId) }
            let generation = connection
            let digest = Self.digest(message.text)
            if let saved = state.requests.first(where: { $0.sourceID == message.messageId }) {
                guard saved.digest == digest, saved.senderID == message.senderId else { return }
                return
            }
            removeExpiredRequests()
            var record = FeishuRequest(sourceID: message.messageId, senderID: message.senderId, digest: digest, received: Date())
            state.requests.append(record)
            guard await persistOrDisable(), connection == generation else { return }
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.split(whereSeparator: \.isWhitespace).first == "/pair" {
                await reject(record.id, text: "此账号已绑定 Orbie。若需更换账号，请在 Mac 设置中解绑。")
                return
            }
            if text == "/status" || text == "/stop" {
                let target = message.replyToMessageId.flatMap { reference in
                    state.requests.first { $0.sourceID == reference || $0.cardID == reference }
                } ?? (message.replyToMessageId == nil && text == "/status" ? state.requests.last(where: { $0.id != record.id && $0.instance != nil }) : nil)
                do {
                    guard let target, !target.rejected, target.instance != nil else { throw FeishuError.invalidState }
                    if text == "/stop" {
                        try await orbie.stop(target)
                    }
                    guard generation == connection else { return }
                    let reply = try await orbie.read(target)
                    guard
                        generation == connection, await observeCompletion(target.id, reply: reply), generation == connection,
                        let current = state.requests.first(where: { $0.id == target.id }) else { return }
                    await reject(record.id, text: reply.displayText(for: current, at: now()))
                } catch { await reject(record.id, text: "未操作。请引用本次绑定的请求或卡片，并在 CtrlX 核对状态。") }
                return
            }
            guard message.rawContentType == "text", !message.hasResources, !text.isEmpty, message.text.utf8.count <= OrbieChatWire.maximumInputBytes else {
                await reject(record.id, text: "未发送。首版只支持不超过 32,000 字节的纯文本。")
                return
            }
            do {
                let snapshot = try await orbie.snapshot()
                guard generation == connection else { return }
                guard
                    snapshot.enabled, snapshot.hasCreation, snapshot.availability == nil, !snapshot.isBusy,
                    let instance = snapshot.instance, let creationID = snapshot.creationID, snapshot.hostID == hostID else {
                    await reject(record.id, text: "未发送。Orbie 正忙或需要处理，请在 CtrlX 检查后重新发送。")
                    return
                }
                record.instance = instance
                record.creationID = creationID
                record.timingStartedAt = record.received
                replace(record)
                guard await persistOrDisable(), generation == connection else { return }
                _ = try await orbie.send(.init(.send(conversationID: OrbieChatWire.mainConversation, id: record.id, text: message.text), expectedHostID: hostID, expectedCreationID: creationID, expectedInstance: instance))
            } catch {
                // A throw can occur after the native write. Keep the stable ID and query it.
                issue = "A submission needs confirmation. Review Orbie in CtrlX."
                if record.instance == nil {
                    await reject(record.id, text: "未发送。Orbie 暂不可用，请在 CtrlX 检查。")
                }
            }
            guard generation == connection else { return }
            processing.remove(message.messageId)
            await refresh()
        }

        private func replace(_ request: FeishuRequest) {
            if let i = state.requests.firstIndex(where: { $0.id == request.id }) {
                state.requests[i] = request
            }
        }

        @discardableResult
        private func removeExpiredRequests() -> Bool {
            let count = state.requests.count
            let cutoff = now().addingTimeInterval(-7 * 86_400)
            state.requests.removeAll {
                ($0.terminal || $0.deliveryUnknown || $0.automaticDeliveryCancelled == true) && $0.received < cutoff
            }
            return count != state.requests.count
        }

        @discardableResult
        private func persistOrDisable() async -> Bool {
            do { try await store.save(state)
                return true
            } catch {
                state.enabled = false
                issue = "Feishu paused because its state could not be saved. Check disk space and reconnect."
                await disconnect()
                return false
            }
        }

        private func reject(_ id: UUID, text: String) async {
            guard let i = state.requests.firstIndex(where: { $0.id == id }), state.binding != nil else { return }
            state.requests[i].rejected = true
            state.requests[i].terminal = true
            guard await persistOrDisable() else { return }
            await deliver(id, reply: .init(text: text, terminal: true))
        }

        private func observeCompletion(_ id: UUID, reply: FeishuReply) async -> Bool {
            guard
                reply.terminal, let index = state.requests.firstIndex(where: { $0.id == id }),
                !state.requests[index].terminal, state.requests[index].observedCompletionAt == nil,
                let start = state.requests[index].timingStartedAt else { return true }
            state.requests[index].observedCompletionAt = max(start, now())
            return await persistOrDisable()
        }

        package func refresh() async {
            guard !refreshing, state.enabled, let binding = state.binding, binding.hostID == hostID else { return }
            refreshing = true
            defer { refreshing = false }
            let generation = connection
            if removeExpiredRequests() {
                guard await persistOrDisable(), connection == generation else { return }
            }
            guard isConnected else { return }
            for request in state.requests where !request.rejected && !request.terminal && !request.deliveryUnknown && request.automaticDeliveryCancelled != true && request.instance != nil && !processing.contains(request.sourceID) {
                do {
                    let reply = try await orbie.read(request)
                    guard connection == generation, isConnected else { return }
                    guard await observeCompletion(request.id, reply: reply), connection == generation, isConnected else { return }
                    await deliver(request.id, reply: reply)
                } catch {
                    guard connection == generation, isConnected else { return }
                    await deliver(request.id, reply: .init(text: "结果未确认。请在 CtrlX 检查原请求，不会自动重新提交。", terminal: true))
                }
            }
        }

        private func deliver(_ id: UUID, reply: FeishuReply) async {
            guard
                isConnected, let binding = state.binding, state.enabled, let i = state.requests.firstIndex(where: { $0.id == id }),
                state.requests[i].automaticDeliveryCancelled != true,
                state.requests[i].nextAttemptAt.map({ $0 <= now() }) ?? true,
                deliveries[id] == nil else { return }
            var record = state.requests[i]
            let digest = Self.digest("\(reply.terminal):\(reply.text)")
            guard !record.deliveryUnknown else { return }
            let timestamp = now()
            if !reply.terminal, let last = record.lastProgressAt, timestamp < last {
                record.lastProgressAt = nil
            }
            if record.deliveredDigest == digest {
                guard
                    !reply.terminal, record.timingStartedAt != nil, !record.textOnly, record.cardID != nil,
                    record.lastProgressAt.map({ timestamp.timeIntervalSince($0) >= 15 }) ?? true else { return }
            }
            if !reply.terminal {
                guard record.lastProgressAt.map({ timestamp.timeIntervalSince($0) >= 3 }) ?? true else { return }
                record.lastProgressAt = timestamp
            }
            record.revision += 1
            // Progress on an existing card (or in text-only mode) cannot create a message.
            // A final update can fall back to a text POST, so its unknown outcome must block replay.
            record.deliveryUnknown = reply.terminal || (!record.textOnly && record.cardID == nil)
            replace(record)
            deliveries[id] = (record.revision, digest, reply.terminal)
            let generation = connection
            guard await persistOrDisable() else { return }
            do {
                guard generation == connection, isConnected else { throw FeishuError.notWritten }
                try await channel.send(.init(type: "deliver", generation: generation, chatID: binding.chatID, replyTo: record.sourceID, cardID: record.cardID, text: Self.preview(reply.displayText(for: record, at: timestamp)), deliveryID: id, revision: record.revision, final: reply.terminal, textOnly: record.textOnly))
            } catch {
                if generation == connection {
                    isConnected = false
                    status = "Disconnected"
                }
                if deliveries[id]?.revision == record.revision {
                    deliveries[id] = nil
                }
                if
                    (error as? FeishuError) == .notWritten,
                    let index = state.requests.firstIndex(where: { $0.id == id && $0.revision == record.revision }) {
                    state.requests[index].deliveryUnknown = false
                    guard await persistOrDisable() else { return }
                }
                guard generation == connection, !isConnected else { return }
                issue = "Feishu delivery interrupted. Use /status to retrieve the result."
                scheduleRestart()
            }
        }

        package static func digest(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        package static func preview(_ text: String) -> String {
            let limit = 20_000
            guard text.utf8.count > limit else { return text }
            let suffix = "\n\n（内容已截断，请在 CtrlX 查看完整回复。）"
            var size = 0
            let prefix = text.prefix { character in
                size += String(character).utf8.count
                return size <= limit - suffix.utf8.count
            }
            return String(prefix) + suffix
        }
    }
#endif

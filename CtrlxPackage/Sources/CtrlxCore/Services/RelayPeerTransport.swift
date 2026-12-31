import CtrlxEncryption
import CtrlxNetworking
import Foundation

/// Socket-scoped, bounded sender. Negotiated credits bound chunks waiting inside the Relay.
/// Enqueue is synchronous so task scheduling cannot reorder a terminal stream.
public actor RelayPeerTransport {
    final private class Job {
        package let id = UUID()
        package let message: WebSocketMessage
        package let plaintext: Data
        package let attachment: Data?
        package let queuedAt = ContinuousClock.now
        package let completion: AsyncStream<Bool>.Continuation
        package let encode: @Sendable (Data) async throws -> EncryptedPayload
        package let send: @Sendable (Data) async -> Bool
        package let isValid: @Sendable () async -> Bool
        package let waitForForwarding: Bool
        package var body: Data?
        package var preparing = false
        package var cancelled = false
        package var offset = 0
        package var pending = 0
        package var logicalBytes: Int {
            plaintext.count + (attachment?.count ?? 0)
        }

        package init(
            message: WebSocketMessage,
            plaintext: Data,
            attachment: Data? = nil,
            completion: AsyncStream<Bool>.Continuation,
            encode: @escaping @Sendable (Data) async throws -> EncryptedPayload,
            send: @escaping @Sendable (Data) async -> Bool,
            isValid: @escaping @Sendable () async -> Bool,
            waitForForwarding: Bool
        ) {
            self.message = message
            self.plaintext = plaintext
            self.attachment = attachment
            self.completion = completion
            self.encode = encode
            self.send = send
            self.isValid = isValid
            self.waitForForwarding = waitForForwarding
        }
    }

    private struct Flight {
        package let frame: RelayTransportFrame
        package let sentAt: ContinuousClock.Instant
    }

    private var jobs: [Job] = []
    private var flights: [String: Flight] = [:]
    private var worker: Task<Void, Never>?
    private var generation = UUID()
    private var sequence = 0
    private var config: RelayTransportConfig = .legacyDefault
    private var peerSupportsBinaryAttachments = false
    private var reassembly = RelayTransportReassembly()
    private var outgoingState = SessionStateWireCache()
    private actor Decoder {
        private var state = SessionStateWireCache()
        package func decode(_ plaintext: Data) throws -> WebSocketMessage {
            let started = ContinuousClock.now
            defer { RelayTrafficMetrics.shared.recordWait(.decoding, since: started) }
            let envelope = try RelayPlaintextCodec.decodeEnvelope(plaintext)
            let json = try state.decode(envelope.json)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let message = try decoder.decode(WebSocketMessage.self, from: json)
            if let attachment = envelope.attachment {
                return try message.attachingBinaryAttachment(attachment)
            }
            return message
        }
    }

    private var incomingDecoder = Decoder()
    private var requestedStateRecovery = false
    private var onFailure: (@Sendable () async -> Void)?
    public var pendingBytes: Int {
        jobs.reduce(0) { $0 + $1.logicalBytes }
    }

    public var transportConfig: RelayTransportConfig {
        config
    }

    public var usesBinaryAttachments: Bool {
        peerSupportsBinaryAttachments
    }

    public func configure(_ newConfig: RelayTransportConfig, binaryAttachments: Bool = false) {
        config = newConfig
        peerSupportsBinaryAttachments = binaryAttachments
        reassembly.configure(for: newConfig)
        kick()
    }

    private var queueIdentifier: String?
    public func setQueueIdentifier(_ identifier: String) {
        queueIdentifier = identifier
        recordQueue()
    }

    public var queueInfo: (depth: Int, oldestWaitMilliseconds: Int, bytes: Int) {
        let age = jobs.first.map { $0.queuedAt.duration(to: .now).components } ?? (seconds: 0, attoseconds: 0)
        return (jobs.count, max(0, Int(age.seconds * 1_000 + age.attoseconds / 1_000_000_000_000_000)), pendingBytes)
    }

    private func recordQueue() {
        guard let queueIdentifier else { return }
        TerminalTransportMetrics.shared.recordQueue(.webSocketSend, id: queueIdentifier, depth: jobs.count, bytes: pendingBytes)
    }

    public var inFlightChunks: Int {
        flights.count
    }

    public init() { }

    public func setOnFailure(_ handler: (@Sendable () async -> Void)?) {
        onFailure = handler
    }

    public func enqueue(
        _ message: WebSocketMessage,
        isValid: @escaping @Sendable () async -> Bool = { true },
        waitForForwarding: Bool = true,
        encode: @escaping @Sendable (Data) async throws -> EncryptedPayload,
        send: @escaping @Sendable (Data) async -> Bool
    ) -> Task<Bool, Never> {
        let plaintext: Data
        let attachment: Data?
        let started = ContinuousClock.now
        do {
            if peerSupportsBinaryAttachments, let detached = message.detachingBinaryAttachment() {
                plaintext = try RelayPayloadLimits.encodeFrame(detached.message)
                attachment = detached.attachment
            } else {
                plaintext = try RelayPayloadLimits.encodeFrame(message)
                attachment = nil
            }
        } catch {
            return Task { false }
        }
        RelayTrafficMetrics.shared.recordWait(.encoding, since: started)
        if case .sessionState = message {
            for job in jobs where !job.preparing && job.body == nil {
                if case .sessionState = job.message {
                    finish(job, sent: false)
                }
            }
        }
        let logicalBytes = plaintext.count + (attachment?.count ?? 0)
        let interactive = message.trafficClass.priority < 2
        let queueMultiplier = config.isExpanded ? (interactive ? 8 : 6) : (interactive ? 4 : 3)
        let queueLimit = queueMultiplier * RelayTransportFrame.maximumMessageBytes
        guard
            jobs.count < (interactive ? 256 : 224), logicalBytes <= RelayPlaintextCodec.maximumBytes,
            pendingBytes + logicalBytes <= queueLimit else {
            if message.trafficClass == .terminal {
                let failed = onFailure
                reset()
                return Task { await failed?()
                    return false
                }
            }
            return Task { false }
        }
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let job = Job(
            message: message,
            plaintext: plaintext,
            attachment: attachment,
            completion: continuation,
            encode: encode,
            send: send,
            isValid: isValid,
            waitForForwarding: waitForForwarding
        )
        jobs.append(job)
        recordQueue()
        kick()
        let jobID = job.id
        return Task { [weak self] in
            await withTaskCancellationHandler {
                for await result in stream {
                    return result
                }
                return false
            } onCancel: {
                Task { [weak self] in await self?.cancelUnstarted(jobID) }
            }
        }
    }

    public func receive(_ data: Data) throws -> WebSocketMessage? {
        let frame = try RelayTransportFrame(decoding: data, maxChunkBytes: RelayTransportConfig.maximumChunkBytes)
        if frame.isAcknowledgement {
            let key = Self.key(frame)
            guard let flight = flights[key] else { return nil } // ACK from a previous peer/connection generation.
            guard flight.frame.total == frame.total else { throw RelayTransportError.invalidFrame }
            flights.removeValue(forKey: key)
            RelayTrafficMetrics.shared.recordWait(.forwarding, since: flight.sentAt)
            if let job = jobs.first(where: { $0.id == frame.id }) {
                job.pending -= 1
                if job.offset == job.body?.count, job.pending == 0 {
                    finish(job, sent: true)
                }
            }
            kick()
            return nil
        }
        guard let payload = try reassembly.append(frame) else { return nil }
        return .encrypted(.init(payload: payload))
    }

    public nonisolated static func encryptLegacy(_ message: WebSocketMessage, using service: E2EEService) async throws -> WebSocketMessage {
        guard message.shouldEncrypt else { return message }
        let encodingStart = ContinuousClock.now
        var effectiveMessage = message
        var plaintext = try RelayPayloadLimits.encodeFrame(effectiveMessage)
        if
            case let .sessionState(state) = effectiveMessage,
            state.unreadCompletedWorkflows != nil || state.unreadCompletedWorkflowCount != nil || state.unreadCompletedWorkflowWatermark != nil {
            let senderKeyID = service.keyId
            let encryptedSize = try? RelayPayloadLimits.encryptedFrameBytes(
                plaintextBytes: plaintext.count,
                senderKeyID: senderKeyID
            )
            if encryptedSize ?? Int.max > RelayPayloadLimits.maxWebSocketFrameBytes {
                let fitted = state.fittingUnreadCompletedWorkflowsForLegacyFrame(senderKeyID: senderKeyID)
                effectiveMessage = .sessionState(fitted)
                plaintext = try RelayPayloadLimits.encodeFrame(effectiveMessage)
            }
        }
        RelayTrafficMetrics.shared.recordWait(.encoding, since: encodingStart)
        let start = ContinuousClock.now
        let payload = try await service.encrypt(plaintext)
        TerminalTransportMetrics.shared.recordDuration(.encryption, since: start)
        RelayTrafficMetrics.shared.recordWait(.encryption, since: start)
        RelayTrafficMetrics.shared.recordMessage(
            effectiveMessage.trafficClass,
            jsonBytes: plaintext.count,
            sealedBytes: payload.ciphertext.count,
            rawBytes: effectiveMessage.rawContentBytes
        )
        return .encrypted(.init(payload: payload))
    }

    public func forceFullState() {
        outgoingState.reset()
    }

    public func requestStateRecovery() -> Bool {
        guard !requestedStateRecovery else { return false }
        requestedStateRecovery = true
        return true
    }

    public func decrypt(_ message: WebSocketMessage, using service: E2EEService) async throws -> WebSocketMessage {
        guard case let .encrypted(envelope) = message else { return message }
        let epoch = generation
        let decryptStarted = ContinuousClock.now
        let plaintext = try await service.decrypt(envelope.payload)
        RelayTrafficMetrics.shared.recordWait(.decryption, since: decryptStarted)
        guard epoch == generation else { throw CancellationError() }
        let result = try await incomingDecoder.decode(plaintext)
        guard epoch == generation else { throw CancellationError() }
        if case .sessionState = result {
            requestedStateRecovery = false
        }
        return result
    }

    public func reset() {
        generation = UUID()
        worker?.cancel()
        worker = nil
        for job in jobs {
            job.completion.yield(false)
            job.completion.finish()
        }
        jobs.removeAll()
        flights.removeAll()
        config = .legacyDefault
        peerSupportsBinaryAttachments = false
        reassembly = RelayTransportReassembly()
        outgoingState.reset()
        incomingDecoder = Decoder()
        requestedStateRecovery = false
        recordQueue()
    }

    private func cancelUnstarted(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }), job.offset == 0 else { return }
        job.cancelled = true
        finish(job, sent: false)
    }

    private func finish(_ job: Job, sent: Bool) {
        jobs.removeAll { $0 === job }
        recordQueue()
        job.completion.yield(sent)
        job.completion.finish()
    }

    private func kick() {
        guard worker == nil else { return }
        let epoch = generation
        worker = Task { [weak self] in await self?.runPump(epoch: epoch) }
    }

    private func runPump(epoch: UUID) async {
        await pump(epoch: epoch)
        if generation == epoch {
            worker = nil
        }
    }

    private func nextJob() -> Job? {
        for job in jobs where job.body == nil && !job.preparing && job.message.trafficClass == .audio {
            if job.queuedAt.duration(to: .now) > .milliseconds(500) {
                finish(job, sent: false)
            }
        }
        var keys: Set<String> = []
        let active = jobs.filter { $0.body != nil }
        let reserved = active.reduce(0) { $0 + ($1.body?.count ?? 0) }
        let allowBulk = flights.count < config.bulkInFlightChunks
        let candidates = jobs.filter { job in
            // A fully written message cannot be overtaken on the same socket.
            // Its ACK still holds a credit, but need not serialize later input.
            if let body = job.body, job.offset == body.count {
                return false
            }
            guard keys.insert(job.message.transportOrderingKey).inserted else { return false }
            let interactive = job.message.trafficClass.priority < 2
            if !interactive, !allowBulk {
                return false
            }
            if let body = job.body {
                return job.offset < body.count
            }
            let activeLimit = config.isExpanded ? (interactive ? 16 : 12) : (interactive ? 8 : 6)
            let reservedLimit = (config.isExpanded ? (interactive ? 8 : 6) : (interactive ? 4 : 3))
                * RelayTransportFrame.maximumMessageBytes
            return active.count < activeLimit
                && reserved + job.logicalBytes + 256 <= reservedLimit
        }
        // Every eighth turn admits the oldest eligible bulk job, preventing starvation.
        sequence &+= 1
        if sequence.isMultiple(of: 8) {
            return candidates.first
        }
        return candidates.min { $0.message.transportSchedulingPriority < $1.message.transportSchedulingPriority }
    }

    private func pump(epoch: UUID) async {
        while
            generation == epoch, !Task.isCancelled, flights.count < config.maximumInFlightChunks,
            let job = nextJob() {
            do {
                let valid = if job.offset > 0 {
                    true
                } else {
                    await job.isValid()
                }
                guard generation == epoch, !Task.isCancelled else { return }
                if !valid {
                    finish(job, sent: false)
                    continue
                }
                if job.body == nil {
                    job.preparing = true
                    RelayTrafficMetrics.shared.recordWait(.sourceQueue, since: job.queuedAt)
                    let kind = job.message.trafficClass
                    let encoded: Data
                    if let attachment = job.attachment, peerSupportsBinaryAttachments {
                        encoded = try RelayPlaintextCodec.encode(job.plaintext, attachment: attachment, compress: false)
                    } else if job.attachment != nil {
                        let fallback = try RelayPayloadLimits.encodeFrame(job.message)
                        encoded = try RelayPlaintextCodec.encode(fallback, compress: false)
                    } else {
                        let plaintext: Data
                        if case .sessionState = job.message {
                            plaintext = try outgoingState.encodeSnapshot(job.plaintext)
                        } else {
                            plaintext = job.plaintext
                        }
                        encoded = try RelayPlaintextCodec.encode(plaintext, compress: kind != .preview && kind != .audio && kind != .file && kind != .egress)
                    }
                    let started = ContinuousClock.now
                    let encrypted = try await job.encode(encoded)
                    TerminalTransportMetrics.shared.recordDuration(.encryption, since: started)
                    RelayTrafficMetrics.shared.recordWait(.encryption, since: started)
                    guard generation == epoch, !Task.isCancelled else { return }
                    let valid = await job.isValid()
                    guard generation == epoch, !Task.isCancelled else { return }
                    guard !job.cancelled, valid else {
                        // A state base cannot advance without delivering its snapshot.
                        if case .sessionState = job.message {
                            outgoingState.reset()
                        }
                        finish(job, sent: false)
                        continue
                    }
                    job.body = try RelayTransportFrame.envelope(encrypted)
                    RelayTrafficMetrics.shared.recordMessage(kind, jsonBytes: job.logicalBytes, sealedBytes: encrypted.ciphertext.count, rawBytes: job.message.rawContentBytes)
                }
                guard let body = job.body else { return }
                let end = min(job.offset + config.chunkBytes, body.count)
                let frame = RelayTransportFrame(id: job.id, offset: job.offset, total: body.count, bytes: body.subdata(in: job.offset..<end))
                let wire = try frame.encode()
                job.offset = end
                job.pending += 1
                flights[Self.key(frame)] = Flight(frame: frame, sentAt: .now)
                guard await job.send(wire) else { throw RelayTransportError.disconnected }
                RelayTrafficMetrics.shared.recordWire(job.message.trafficClass, bytes: wire.count)
                guard generation == epoch else { return }
                if job.offset == body.count, !job.waitForForwarding {
                    job.completion.yield(true)
                    job.completion.finish()
                }
            } catch {
                guard generation == epoch else { return }
                reset()
                await onFailure?()
                return
            }
        }
    }

    /// Pacing can legitimately exceed RPC deadlines at an operator-selected low
    /// rate. Socket liveness owns connection failure; credits bound queued work.
    private static func key(_ frame: RelayTransportFrame) -> String {
        "\(frame.id):\(frame.offset)"
    }
}

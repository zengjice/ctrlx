import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import Foundation

/// Socket ownership stays alive even while its observable UI projection is busy.
package actor HostTerminalConnection {
    private let socket: URLSessionWebSocketTask
    private let crypto: E2EEService
    private let transport: RelayPeerTransport
    private let viewerID: String
    private let streams: TerminalStreamService?
    private let executor: TmuxCommandExecutor?
    private let egressGateway: HostEgressGateway?
    private let deliver: @MainActor @Sendable (WebSocketMessage, UUID, ContinuousClock.Instant?, ContinuousClock.Instant) async -> Void
    private let deliverDirectory: @MainActor @Sendable (CommandMessage, ListRoomDirectories, UUID, ContinuousClock.Instant?) async -> Void
    private let failed: @MainActor @Sendable () async -> Void
    private var active = true
    private var suspension: Task<Void, Never>?
    private var ready = false
    private var epoch = UUID()
    private var commandToken = UUID()
    private var admission: Task<Task<Bool, Never>, Never>?
    private var supportsTransport = false
    private var supportsBinaryAttachments = false
    private var egressEnabled = false
    private var egressChannel: EgressInboundChannel<EgressTunnelMessage>?
    private var relayAdvertisedTransport = false
    private var peer: ViewerConnectedMessage?
    private struct UIMessage: Sendable {
        package let message: WebSocketMessage
        package let size: Int
        package let epoch: UUID
        package let business: Bool
        package let deadline: ContinuousClock.Instant?
        package let sharedLayoutCommand: CommandMessage?
        package let admittedAt: ContinuousClock.Instant
    }

    private struct FitProjection: Sendable {
        package let command: CommandMessage
        package let admittedAt: ContinuousClock.Instant
        package let epoch: UUID
        package let broadcast: Bool
    }

    private var uiMessages: [UIMessage] = []
    private let fitCommitted: @MainActor @Sendable () async -> Void
    private let selectionCommitted: @MainActor @Sendable () async -> Void
    private var pendingFit: FitProjection?
    private var fitWorker: Task<Void, Never>?
    private var uiBytes = 0
    private var maxUIBytes = 4 * 1_024 * 1_024
    private var uiWorker: Task<Void, Never>?
    private var directoryDeliveries: [UUID: Task<Void, Never>] = [:]
    private var commands: [(CommandMessage, ContinuousClock.Instant, Int, Bool)] = []
    private var commandBytes = 0
    private var commandWorker: Task<Void, Never>?
    private var writes: Task<Bool, Never>?
    private var pingWorker: Task<Void, Never>?
    private var lastReceived = ContinuousClock.now
    private let pingInterval: Int
    private let pongTimeout: Int

    package init(
        socket: URLSessionWebSocketTask,
        crypto: E2EEService,
        transport: RelayPeerTransport,
        viewerID: String,
        streams: TerminalStreamService?,
        executor: TmuxCommandExecutor?,
        egressGateway: HostEgressGateway? = nil,
        pingInterval: Int,
        pongTimeout: Int,
        deliver: @escaping @MainActor @Sendable (WebSocketMessage, UUID, ContinuousClock.Instant?, ContinuousClock.Instant) async -> Void,
        deliverDirectory: @escaping @MainActor @Sendable (CommandMessage, ListRoomDirectories, UUID, ContinuousClock.Instant?) async -> Void = { _, _, _, _ in },
        failed: @escaping @MainActor @Sendable () async -> Void,
        fitCommitted: @escaping @MainActor @Sendable () async -> Void,
        selectionCommitted: @escaping @MainActor @Sendable () async -> Void = { }
    ) {
        self.pingInterval = pingInterval
        self.pongTimeout = pongTimeout
        self.socket = socket
        self.crypto = crypto
        self.transport = transport
        self.viewerID = viewerID
        self.streams = streams
        self.executor = executor
        self.egressGateway = egressGateway
        self.deliver = deliver
        self.deliverDirectory = deliverDirectory
        self.failed = failed
        self.fitCommitted = fitCommitted
        self.selectionCommitted = selectionCommitted
    }

    package func configure(
        ready: Bool,
        transport: Bool,
        binaryAttachments: Bool = false,
        egressEnabled: Bool = false,
        egressChannel: EgressInboundChannel<EgressTunnelMessage>? = nil,
        peer: ViewerConnectedMessage?,
        expectedEpoch: UUID?
    ) {
        guard expectedEpoch == epoch else { return }
        self.ready = ready
        supportsTransport = transport
        supportsBinaryAttachments = binaryAttachments
        self.egressEnabled = egressEnabled
        self.egressChannel = egressChannel
        self.peer = peer
    }

    package var currentEpoch: UUID {
        epoch
    }

    /// Current epoch only while active and ready (neither closed nor in `suspendTerminal()`).
    /// Immediately returns `nil` when disconnect, unpair, replacement, or close starts,
    /// even while slow terminal stream cleanup is still running.
    package var liveReadyEpoch: UUID? {
        (active && ready) ? epoch : nil
    }

    package func receive() async {
        await transport.setQueueIdentifier("host:\(viewerID)")
        await transport.setOnFailure { [weak self] in await self?.transportFailed() }
        pingWorker = Task { [weak self] in await self?.keepAlive() }
        do {
            while active, !Task.isCancelled {
                let incoming = try await socket.receive()
                let receivedAt = ContinuousClock.now
                lastReceived = receivedAt
                let bytes: Data
                switch incoming {
                case let .data(data): bytes = data
                case let .string(text): bytes = Data(text.utf8)
                @unknown default: continue
                }
                let message: WebSocketMessage
                if RelayTransportFrame.recognizes(bytes) {
                    let frame = try RelayTransportFrame(decoding: bytes, maxChunkBytes: RelayTransportConfig.maximumChunkBytes)
                    if frame.isAcknowledgement {
                        _ = try await transport.receive(bytes)
                        continue
                    }
                    guard relayAdvertisedTransport else { throw RelayTransportError.invalidFrame }
                    guard let assembled = try await transport.receive(bytes) else { continue }
                    message = assembled
                } else {
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    message = try decoder.decode(WebSocketMessage.self, from: bytes)
                }
                let decrypted = try await transport.decrypt(message, using: crypto)
                guard active, !Task.isCancelled else { break }
                switch decrypted {
                case let .hostRegistered(registration):
                    relayAdvertisedTransport = registration.relayTransportVersion == RelayTransportFrame.version
                    maxUIBytes = (registration.relayTransportConfig?.isExpanded == true ? 8 : 4) * 1_024 * 1_024
                case let .relayTransportConfig(config):
                    maxUIBytes = (config.isExpanded ? 8 : 4) * 1_024 * 1_024
                case .ping:
                    _ = await sendPlain(.pong)
                    continue
                case .pong:
                    break
                case .viewerDisconnected,
                     .unpaired,
                     .hostSubscriptionInactive:
                    await suspendTerminal()
                case let .error(error) where error.relayAccess != nil:
                    await suspendTerminal()
                case let .viewerConnected(next):
                    let replaced = peer?.connectionID != nil && !next.isSameConnection(as: peer)
                    let changedKey = peer.map { $0.publicKey != next.publicKey || $0.publicKeyId != next.publicKeyId } ?? false
                    if replaced || changedKey {
                        await suspendTerminal()
                    }
                default:
                    break
                }
                let authenticated: Bool
                if case .encrypted = message {
                    authenticated = true
                } else {
                    authenticated = false
                }
                guard authenticated || !decrypted.shouldEncrypt else { throw RelayTransportError.invalidFrame }
                if authenticated, case let .egressTunnel(egress) = decrypted {
                    guard ready, egressEnabled else { continue }
                    // Non-blocking bounded FIFO delivery directly to HostEgressGateway off MainActor.
                    if let channel = egressChannel, !channel.enqueue(egress) {
                        // Detach inbound channel immediately while keeping `egressEnabled = true`
                        // so outbound `.policyUpdate(false)` and `.close(.protocolError)` still flush (Review #8).
                        egressChannel = nil
                        let targetViewerID = viewerID
                        let targetEpoch = epoch
                        Task { [egressGateway] in
                            await egressGateway?.resetViewer(viewerID: targetViewerID, expectedEpoch: targetEpoch, reason: .protocolError)
                        }
                    }
                    continue
                }
                if
                    authenticated, ready, streams != nil, let executor, case let .command(command) = decrypted,
                    Self.isTerminal(command.command) {
                    let size = try RelayPayloadLimits.encodeFrame(.command(command)).count
                    guard commands.count < 256, commandBytes + size <= 4 * 1_024 * 1_024 else { throw RelayTransportError.disconnected }
                    commandBytes += size
                    commands.append((command, receivedAt, size, executor.admitTerminalInput(command, receivedAt: receivedAt)))
                    startCommands()
                } else if
                    authenticated, ready, case let .command(command) = decrypted,
                    case let .listSessionDirectories(spec) = command.command {
                    // Read-only directory listings bypass the serial UI worker so an earlier
                    // slow ordinary command cannot head-of-line block directory browsing.
                    guard directoryDeliveries.count < 64, directoryDeliveries[command.id] == nil else {
                        _ = enqueueEncrypted(.commandResponse(.failure(for: command.id, error: FileBrowserLimits.busyError)))
                        continue
                    }
                    let requestEpoch = epoch
                    let deadline = command.readDeadline
                    let deliveryID = command.id
                    directoryDeliveries[deliveryID] = Task { [weak self, deliverDirectory] in
                        if !Task.isCancelled, await self?.isReadyForDirectory(epoch: requestEpoch) == true {
                            await deliverDirectory(command, spec, requestEpoch, deadline)
                        }
                        await self?.finishDirectoryDelivery(deliveryID)
                    }
                } else {
                    let size = try RelayPayloadLimits.encodeFrame(message).count
                    guard uiMessages.count < 1_024, uiBytes + size <= maxUIBytes else {
                        throw RelayTransportError.disconnected
                    }
                    let deadline: ContinuousClock.Instant?
                    let sharedLayoutCommand: CommandMessage?
                    if case let .command(command) = decrypted {
                        // File transfer stays off the keyboard FIFO, but its eventual
                        // paste must be admitted before waiting for the UI worker.
                        if
                            authenticated, ready, case .sendDroppedFiles = command.command, let executor,
                            !executor.admitTerminalInput(command, receivedAt: receivedAt) {
                            _ = enqueueEncrypted(.commandResponse(.failure(for: command.id, error: AgentWorkflowInputGate.rejectedInput.localizedDescription)))
                            continue
                        }
                        deadline = command.readDeadline
                        sharedLayoutCommand = if case .setSharedTerminalLayout = command.command {
                            command
                        } else {
                            nil
                        }
                    } else {
                        deadline = nil
                        sharedLayoutCommand = nil
                    }
                    uiMessages.append(.init(
                        message: message, size: size, epoch: epoch, business: decrypted.shouldEncrypt,
                        deadline: deadline, sharedLayoutCommand: sharedLayoutCommand, admittedAt: receivedAt
                    ))
                    uiBytes += size
                    startUI()
                }
            }
        } catch {
            if active {
                await close()
                await failed()
            }
        }
    }

    private static func isTerminal(_ command: CommandType) -> Bool {
        switch command {
        case .startTerminalStream,
             .stopTerminalStream,
             .sendRawInput,
             .sendKeystroke,
             .pasteTerminalText,
             .expandCodexQuestions,
             .resizeTmuxPane,
             .selectTmuxPane,
             .selectTmuxWindow,
             .cancelOperation: true
        default: false
        }
    }

    private func startCommands() {
        guard commandWorker == nil else { return }
        let token = UUID()
        commandToken = token
        commandWorker = Task { [weak self] in await self?.drainCommands(token: token) }
    }

    private func drainCommands(token: UUID) async {
        while active, ready, !commands.isEmpty, !Task.isCancelled {
            let (command, queuedAt, size, admitted) = commands.removeFirst()
            HostTerminalRequestMetrics.record(command, stage: "queue", since: queuedAt)
            let requestEpoch = epoch
            let started = ContinuousClock.now
            let response: CommandResponseMessage
            var projection: TmuxCommandExecutor.TerminalProjection = .none
            do {
                guard admitted else { throw AgentWorkflowInputGate.rejectedInput }
                switch command.command {
                case let .startTerminalStream(spec):
                    try await streams?.startStreaming(
                        paneId: command.paneId,
                        target: command.paneId,
                        viewerId: viewerID,
                        leaseId: spec.leaseId,
                        expectedWorkspacePane: command.expectedWorkspacePane
                    )
                    response = .success(for: command.id)
                case let .stopTerminalStream(spec):
                    await streams?.stopStreaming(paneId: command.paneId, viewerId: viewerID, leaseId: spec.leaseId)
                    response = .success(for: command.id)
                default:
                    let result = await AgentWorkflowInputGate.$receivedAt.withValue(queuedAt) {
                        await executor?.executeTerminal(command)
                    }
                    response = result?.response ?? .failure(for: command.id, error: "Host unavailable.")
                    projection = result?.projection ?? .none
                }
            } catch {
                response = .failure(for: command.id, error: error.localizedDescription)
            }
            HostTerminalRequestMetrics.record(command, stage: "execution", since: started)
            if active, ready, requestEpoch == epoch, command.command.requiresResponse {
                let replying = ContinuousClock.now
                _ = await sendEncrypted(.commandResponse(response))
                HostTerminalRequestMetrics.record(command, stage: "replyForwarded", since: replying)
                if active, ready, requestEpoch == epoch, response.success, projection != .none {
                    let requiresBroadcast = projection == .layoutAndBroadcast
                        || (pendingFit?.epoch == requestEpoch && pendingFit?.broadcast == true)
                    pendingFit = .init(command: command, admittedAt: .now, epoch: requestEpoch, broadcast: requiresBroadcast)
                    startFitProjection()
                }
            }
            if requestEpoch == epoch {
                commandBytes -= size
            }
        }
        if commandToken == token {
            commandWorker = nil
        }
    }

    private func finishDirectoryDelivery(_ id: UUID) {
        directoryDeliveries.removeValue(forKey: id)
    }

    private func isReadyForDirectory(epoch requestEpoch: UUID) -> Bool {
        active && ready && epoch == requestEpoch
    }

    private func startUI() {
        guard uiWorker == nil else { return }
        uiWorker = Task { [weak self] in await self?.drainUI() }
    }

    private func drainUI() async {
        while active, !uiMessages.isEmpty, !Task.isCancelled {
            let event = uiMessages.removeFirst()
            if !event.business || event.epoch == epoch {
                await deliverUI(event)
            }
            if active {
                uiBytes -= event.size
            }
        }
        uiWorker = nil
    }

    @MainActor
    private func deliverUI(_ event: UIMessage) async {
        guard !Task.isCancelled else { return }
        if let command = event.sharedLayoutCommand {
            HostTerminalRequestMetrics.record(command, stage: "queue", since: event.admittedAt)
        }
        await deliver(event.message, event.epoch, event.deadline, event.admittedAt)
    }

    private func startFitProjection() {
        guard active, ready, pendingFit != nil, fitWorker == nil else { return }
        fitWorker = Task { [weak self] in await self?.drainFitProjections() }
    }

    private func drainFitProjections() async {
        // A slow refresh must not hold the request inbox. Keep one running
        // refresh and only the latest pending Fit, including across peer changes.
        while active, ready, !Task.isCancelled, let pending = pendingFit {
            pendingFit = nil
            if pending.epoch == epoch {
                await projectFit(pending)
            }
        }
        fitWorker = nil
        startFitProjection()
    }

    @MainActor
    private func projectFit(_ pending: FitProjection) async {
        guard !Task.isCancelled else { return }
        HostTerminalRequestMetrics.record(pending.command, stage: "uiProjectionQueue", since: pending.admittedAt)
        if pending.broadcast {
            await fitCommitted()
        } else {
            await selectionCommitted()
        }
        guard !Task.isCancelled else { return }
        HostTerminalRequestMetrics.record(pending.command, stage: "uiProjection", since: pending.admittedAt)
    }

    package func sendEncrypted(_ message: WebSocketMessage) async -> Bool {
        await enqueueEncrypted(message).value
    }

    package func enqueueEncrypted(_ message: WebSocketMessage) -> Task<Bool, Never> {
        let previous = admission
        let requestEpoch = epoch
        let next = Task { [weak self] () -> Task<Bool, Never> in
            _ = await previous?.value
            guard let self else { return Task { false } }
            return await self.admit(message, epoch: requestEpoch)
        }
        admission = next
        return Task { await (await next.value).value }
    }

    private func admit(_ message: WebSocketMessage, epoch requestEpoch: UUID) async -> Task<Bool, Never> {
        guard active, requestEpoch == epoch else { return Task { false } }
        if !ready, message.messageType != "peerHello" {
            return Task { false }
        }
        if case .egressTunnel = message {
            guard supportsTransport, supportsBinaryAttachments, egressEnabled else {
                return Task { false }
            }
        }
        if supportsTransport, message.shouldEncrypt, message.messageType != "peerHello" {
            let waitForForwarding = switch message {
            case .terminalStream,
                 .browserAudio: false
            default: true
            }
            return await transport.enqueue(
                message,
                isValid: { [weak self] in await self?.isActive(epoch: requestEpoch) == true },
                waitForForwarding: waitForForwarding,
                encode: { [crypto] in try await crypto.encrypt($0) },
                send: { [weak self] in await self?.write($0, epoch: requestEpoch) == true }
            )
        }
        let previous = writes
        let write = Task { [weak self, crypto] in
            _ = await previous?.value
            guard let self, await self.isActive(epoch: requestEpoch) else { return false }
            do {
                let encrypted = try await RelayPeerTransport.encryptLegacy(message, using: crypto)
                return try await self.write(RelayPayloadLimits.encodeFrame(encrypted), epoch: requestEpoch)
            } catch { return false }
        }
        writes = write
        return write
    }

    package func queueSnapshot() async -> TerminalSendQueueSnapshot {
        let info = await transport.queueInfo
        return .init(depth: info.depth, oldestWaitMilliseconds: info.oldestWaitMilliseconds)
    }

    private func isActive() -> Bool {
        active
    }

    private func isActive(epoch requestEpoch: UUID) -> Bool {
        active && epoch == requestEpoch
    }

    private func sendPlain(_ message: WebSocketMessage) async -> Bool {
        do { return try await write(RelayPayloadLimits.encodeFrame(message)) }
        catch { return false }
    }

    private func write(_ data: Data, epoch requestEpoch: UUID? = nil) async -> Bool {
        guard requestEpoch.map({ $0 == epoch }) ?? true else { return false }
        guard active else { return false }
        do { try await socket.send(.data(data))
            return active && (requestEpoch.map { $0 == epoch } ?? true)
        } catch { return false }
    }

    private func transportFailed() async {
        guard active else { return }
        await close()
        socket.cancel(with: .goingAway, reason: nil)
        Task { @MainActor [failed] in await failed() }
    }

    private func keepAlive() async {
        while active, !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(pingInterval)) } catch { return }
            guard active else { return }
            let sentAt = ContinuousClock.now
            guard await sendPlain(.ping) else { break }
            do { try await Task.sleep(for: .seconds(pongTimeout)) } catch { return }
            if lastReceived < sentAt {
                break
            }
        }
        if active {
            await close()
            socket.cancel(with: .goingAway, reason: nil)
            await failed()
        }
    }

    private func suspendTerminal() async {
        if let suspension {
            await suspension.value
            return
        }
        let previousEpoch = epoch
        ready = false
        egressEnabled = false
        egressChannel = nil
        supportsBinaryAttachments = false
        epoch = UUID()
        commandToken = UUID()
        commands.removeAll()
        commandBytes = 0
        commandWorker?.cancel()
        commandWorker = nil
        pendingFit = nil
        fitWorker?.cancel()
        for task in directoryDeliveries.values {
            task.cancel()
        }
        directoryDeliveries.removeAll()
        let cleanup = Task {
            // Reset egress streams immediately in parallel with transport/terminal cleanup so
            // slow tmux stream teardown can never delay egress socket release beyond < 200 ms (Review #13).
            async let egressReset: Void = {
                await egressGateway?.resetViewer(viewerID: viewerID, expectedEpoch: previousEpoch)
            }()
            await transport.reset()
            await streams?.stopStreams(for: viewerID)
            await egressReset
            suspension = nil
        }
        suspension = cleanup
        await cleanup.value
    }

    package func close() async {
        if !active {
            await suspension?.value
            return
        }
        active = false
        await suspendTerminal()
        uiWorker?.cancel()
        uiMessages.removeAll()
        uiBytes = 0
        writes?.cancel()
        pingWorker?.cancel()
        await transport.reset()
    }
}

@TerminalIOActor
final package class HostTerminalConnections: TerminalStreamSending {
    private struct Entry {
        package let connection: HostTerminalConnection
        package var admission: Task<Task<Bool, Never>, Never>?
    }

    private var connections: [String: Entry] = [:]
    package nonisolated init() { }
    package func register(_ connection: HostTerminalConnection, viewerID: String) {
        connections[viewerID] = Entry(connection: connection)
    }

    package func remove(viewerID: String, connection: HostTerminalConnection) {
        if connections[viewerID]?.connection === connection {
            connections.removeValue(forKey: viewerID)
        }
    }

    package func terminalSendQueueSnapshot(for viewerId: String) async -> TerminalSendQueueSnapshot {
        await connections[viewerId]?.connection.queueSnapshot() ?? .empty
    }

    package func sendTerminalStream(_ message: TerminalStreamMessage, to viewerIds: Set<String>, leaseIDs: [String: UUID]) async {
        // Install all per-viewer admissions before suspension; concurrent fan-out
        // cannot reorder the second viewer while the first actor is being entered.
        var sends: [Task<Bool, Never>] = []
        for viewerID in viewerIds {
            guard var entry = connections[viewerID] else { continue }
            let previous = entry.admission
            let connection = entry.connection
            let frame = WebSocketMessage.terminalStream(message.withLeaseId(leaseIDs[viewerID]))
            let next = Task {
                _ = await previous?.value
                return await connection.enqueueEncrypted(frame)
            }
            entry.admission = next
            connections[viewerID] = entry
            sends.append(Task { await (await next.value).value })
        }
        await withTaskGroup(of: Void.self) { group in
            for send in sends {
                group.addTask { _ = await send.value }
            }
        }
    }
}

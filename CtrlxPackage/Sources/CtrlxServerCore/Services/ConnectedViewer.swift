import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Logging

package struct TerminalSendQueueSnapshot: Equatable, Sendable {
    package let depth: Int
    package let oldestWaitMilliseconds: Int

    package static let empty = TerminalSendQueueSnapshot(depth: 0, oldestWaitMilliseconds: 0)
}

/// Represents a connection to a single paired viewer.
///
/// This wraps WebSocket communication with viewer-specific metadata and provides
/// a cleaner interface for managing individual viewer connections.
@Observable
@MainActor
final public class ConnectedViewer: Identifiable {
    // MARK: - Connection State

    /// Current connection state
    public enum ConnectionState: Equatable, Sendable {
        case disconnected
        case connecting
        case connected
        case reconnecting(attempt: Int)
        case error(String)

        public var isConnected: Bool {
            if case .connected = self {
                return true
            }
            return false
        }

        public var statusText: String {
            switch self {
            case .disconnected: "Disconnected"
            case .connecting: "Connecting..."
            case .connected: "Connected"
            case let .reconnecting(attempt): "Reconnecting (\(attempt))..."
            case let .error(message): "Error: \(message)"
            }
        }
    }

    // MARK: - Properties

    private let logger = Logger(label: "com.jicezeng.ctrlx.connectedviewer")
    @ObservationIgnored private var quickPhraseSync: QuickPhraseSyncSession?

    package func configureQuickPhraseSync(store: QuickPhraseStore) {
        quickPhraseSync?.reset()
        quickPhraseSync = QuickPhraseSyncSession(store: store, pairID: id) { [weak self] message in
            await self?.sendEncrypted(.quickPhraseSync(message))
        }
    }

    @ObservationIgnored
    @Dependency(PushNotificationLogService.self) private var pushNotificationLog

    /// Unique identifier (same as pairId)
    public let id: String

    /// The paired viewer's display name
    public var viewerName: String {
        pairedViewer.displayName
    }

    /// The paired viewer data
    public let pairedViewer: PairedViewer

    /// The E2EE service for this connection
    public let e2eeService: E2EEService

    /// Current connection state
    public private(set) var state: ConnectionState = .disconnected

    public var onRoomsChanged: (@MainActor @Sendable (Int) -> Void)?

    /// Live verified partner E2EE key identity for the current connection.
    public var livePartnerIdentity: (publicKey: String, keyID: String)? {
        guard !partnerPublicKey.isEmpty, !partnerPublicKeyId.isEmpty else { return nil }
        return (partnerPublicKey, partnerPublicKeyId)
    }

    /// Whether a viewer device is currently connected via WebSocket
    public private(set) var isViewerConnected = false

    /// Name of the connected viewer device (if known)
    public private(set) var connectedViewerDeviceName: String?

    /// Structured version-mismatch result, set when the viewer's peerHello fails
    /// compatibility and cleared on the next connection attempt. The human-readable
    /// text is still carried on the `.error` state; this property lets the UI
    /// render update-required affordances without string parsing.
    public private(set) var versionMismatch: VersionCompatibility.VersionMismatch?

    // MARK: - Private Properties

    /// The WebSocket task
    private var webSocketTask: URLSessionWebSocketTask?

    /// The URL session for WebSocket connections
    private var urlSession: URLSession?

    /// Device ID for registration
    private var hostDeviceId = ""

    /// Device name for registration
    private var hostDeviceName = ""

    /// Username of the host user
    private var username = ""

    /// Public key for E2EE (Base64-encoded)
    private var publicKey = ""

    /// Public key ID for E2EE
    private var publicKeyId = ""

    /// Server URL for reconnection
    private var serverURL: URL?

    /// Whether we should attempt reconnection
    private var shouldReconnect = false

    public private(set) var relayAccessRestriction: RelayAccessFailure?

    /// Current reconnection attempt
    private var reconnectionAttempt = 0

    /// Maximum backoff delay in seconds (capped exponential backoff)
    private let maxBackoffDelay = 60

    /// Seconds between keep-alive pings.
    private let pingIntervalSeconds: Int

    /// Seconds to wait for a pong (or any other inbound frame) after a keep-alive
    /// ping before treating the socket as half-open.
    private let pongTimeoutSeconds: Int

    /// Set right before a keep-alive ping is sent, cleared on ANY inbound frame.
    /// If it is still set when the pong deadline elapses, the socket produced no
    /// traffic for a full cycle and is treated as dead. This catches half-open
    /// sockets after a network switch, which `URLSession` does not surface as a
    /// `receive()` error — without it the host stays `.connected` while nothing flows.
    private var awaitingPong = false

    /// Task for delayed reconnection
    private var reconnectionDelayTask: Task<Void, Never>?

    /// Task for receiving messages
    private var peerTransport = RelayPeerTransport()
    private let messageInbox = RelayMessageInbox()
    private var relaySupportsTransport = false
    private var peerSupportsTransport = false
    private var localTransportHelloSent = false
    private var relayTransportConfig: RelayTransportConfig?
    private var peerMaxTransportChunkBytes: Int?
    private var peerSupportsBinaryAttachments = false
    public private(set) var peerSupportsEgressClient = false
    private var egressGateway: HostEgressGateway?
    private var egressAuthorizationProvider: (@MainActor @Sendable (_ publicKey: String, _ publicKeyID: String) -> Bool)?
    private var fallbackEgressEpoch = UUID()
    private var fallbackEgressChannel: EgressInboundChannel<EgressTunnelMessage>?
    private var activeEgressGatewayEpoch: UUID?
    private var peerConnection: ViewerConnectedMessage?
    private var statePush: Task<Void, Never>?
    private var statePushRequested = false
    private var pendingStateSnapshot: SessionStateMessage?
    private var pendingStateSnapshotStatusRevision: UInt64?
    private var agentStatusRevision: UInt64 = 0

    private var receiveTask: Task<Void, Never>?
    private var connectionCleanup: Task<Void, Never>?
    private var terminalMessageEpoch: UUID?
    private var terminalConnection: HostTerminalConnection?
    private var terminalRuntime: TerminalStreamService?
    private var terminalExecutor: TmuxCommandExecutor?
    private var terminalConnections: HostTerminalConnections?

    package func configureTerminalRuntime(_ runtime: TerminalStreamService, executor: TmuxCommandExecutor, connections: HostTerminalConnections) {
        terminalRuntime = runtime
        terminalExecutor = executor
        terminalConnections = connections
    }

    package func configureEgressGateway(
        _ gateway: HostEgressGateway,
        authorizationProvider: @escaping @MainActor @Sendable (_ publicKey: String, _ publicKeyID: String) -> Bool
    ) {
        egressGateway = gateway
        egressAuthorizationProvider = authorizationProvider
    }

    /// Current live encrypted handshake status for gating initial legacy-pairing confirmation.
    public var liveEgressClientState: LiveEgressClientState {
        guard state.isConnected, isViewerConnected else { return .disconnected }
        let connectionEpoch: UUID
        if terminalConnection != nil {
            guard let terminalMessageEpoch else { return .disconnected }
            connectionEpoch = terminalMessageEpoch
        } else {
            connectionEpoch = fallbackEgressEpoch
        }
        return .connected(
            partnerPublicKey: partnerPublicKey,
            partnerPublicKeyId: partnerPublicKeyId,
            supportsEgressClient: peerSupportsEgressClient,
            connectionEpoch: connectionEpoch
        )
    }

    /// Verifies the live encrypted handshake directly against `HostTerminalConnection`
    /// so a disconnect/unpair/replacement already inside `suspendTerminal()` (e.g. waiting
    /// on slow terminal stream stop) fails closed immediately before UI delivery catches up.
    public func verifiedLiveEgressClientState() async -> LiveEgressClientState {
        guard state.isConnected, isViewerConnected else { return .disconnected }
        if let terminalConnection {
            guard let expectedEpoch = terminalMessageEpoch else { return .disconnected }
            guard await terminalConnection.liveReadyEpoch == expectedEpoch else { return .disconnected }
            guard
                state.isConnected,
                isViewerConnected,
                self.terminalConnection === terminalConnection,
                terminalMessageEpoch == expectedEpoch
            else { return .disconnected }
            return .connected(
                partnerPublicKey: partnerPublicKey,
                partnerPublicKeyId: partnerPublicKeyId,
                supportsEgressClient: peerSupportsEgressClient,
                connectionEpoch: expectedEpoch
            )
        }
        return .connected(
            partnerPublicKey: partnerPublicKey,
            partnerPublicKeyId: partnerPublicKeyId,
            supportsEgressClient: peerSupportsEgressClient,
            connectionEpoch: fallbackEgressEpoch
        )
    }

    /// Whether the active Relay + peer session supports egress tunneling over v2 + CXP3.
    public var canUseEgressTunnelTransport: Bool {
        isViewerConnected
            && relaySupportsTransport
            && peerSupportsTransport
            && peerSupportsBinaryAttachments
            && localTransportHelloSent
            && peerSupportsEgressClient
    }

    /// Refreshes and pushes the authoritative egress authorization state for this viewer.
    public func refreshEgressAuthorization() async {
        guard canUseEgressTunnelTransport, let egressGateway else { return }
        let authorized = egressAuthorizationProvider?(partnerPublicKey, partnerPublicKeyId) ?? false
        await egressGateway.setViewerAuthorization(viewerID: id, authorized: authorized)
    }

    /// Task for ping/pong keep-alive
    private var pingTask: Task<Void, Never>?

    /// Task for retrying registration if the first attempt is dropped
    private var registrationRetryTask: Task<Void, Never>?
    private let handshakeRecovery = RelayHandshakeRecovery()
    private let handshakeRetryInterval: Duration
    private var reconnectingManually = false
    private var disconnectRevision: UInt64 = 0

    /// Serial chain for input commands (keystrokes, raw input, clipboard paste).
    /// Each new command awaits the previous one to preserve WebSocket ordering.
    private var pendingInputCommand: Task<Void, Never>?
    @ObservationIgnored private let fileRequests = FileBrowserCommandQueue(limit: FileBrowserLimits.expandedConcurrentRequests)
    @ObservationIgnored private var fileUploads = HostFileUploads()
    @ObservationIgnored private let directoryRequests = DirectoryListingCommandQueue(limit: 4)
    @ObservationIgnored private let browserRequests = FileBrowserCommandQueue(limit: 4)

    /// Serial chain for outbound encrypted messages. Encrypted sends have multiple
    /// suspension points (E2EE check, encrypt, WebSocket send), so concurrent
    /// callers can interleave and reorder messages on the wire. Chaining each
    /// send on the previous one guarantees viewers receive messages in the same
    /// order the host enqueued them — critical for hook events vs. session state
    /// pushes, which would otherwise race and leave `claudeSession` wiped on the
    /// viewer.
    private var pendingSend: Task<Void, Never>?
    private var transportAdmission: Task<Task<Bool, Never>, Never>?
    private var pendingSendBytes = 0
    private var pendingSendEnqueuedAt: [UUID: ContinuousClock.Instant] = [:]
    private var connectionGeneration = ConnectionGeneration()

    /// Partner's public key received during registration or connection (Base64-encoded)
    private var partnerPublicKey: String

    /// Partner's public key ID
    private var partnerPublicKeyId: String

    /// Last authenticated Hello for this paired key, including while offline.
    private var supportsStableAgentNotifications = false

    // MARK: - Callbacks

    /// Called when a command is received from viewer
    package var onTerminalLayoutChanged: (@MainActor @Sendable () async -> Void)?
    package var onTerminalSelectionChanged: (@MainActor @Sendable () async -> Void)?
    public var onCommand: (@MainActor @Sendable (CommandMessage) async -> CommandResponseMessage?)?
    /// Called after a connection-owned file upload finishes successfully.
    package var onFileUploadFinished: (@MainActor @Sendable (String, UUID?) -> Void)?

    /// Called when session state is requested by viewer
    public var onSessionStateRequest: (@Sendable () async -> SessionStateMessage)?

    /// Called when connection state changes
    public var onConnectionStateChange: (@Sendable (ConnectionState) async -> Void)?

    /// Called when partner's public key is received (for persisting to settings)
    public var onPartnerKeyReceived: (@MainActor @Sendable (String, String) async -> Void)?

    public var onStableAgentNotificationsReceived: (@MainActor @Sendable (Bool, String, String) -> Void)?

    public var onEgressClientCapabilityReceived: (@MainActor @Sendable (Bool, String, String) -> Void)?

    /// Called when the partner's device name is received (for persisting to settings).
    /// Fires whenever the relay reports a (possibly updated) viewer device name —
    /// e.g. on `HostRegisteredMessage.viewerDeviceName` or `ViewerConnectedMessage.deviceName`.
    public var onPartnerDeviceNameReceived: (@MainActor @Sendable (String) async -> Void)?

    /// Called when the server notifies that this pairing was removed by the other side
    public var onUnpaired: (@MainActor @Sendable () async -> Void)?

    /// Called when the server reports the host's subscription is no longer active.
    public var onSubscriptionRequired: (@MainActor @Sendable () async -> Void)?

    /// Provides the current pending-attention session count, used as the badge
    /// value on outgoing push notifications so the iOS app icon badge stays in
    /// sync with the host's needs-attention count.
    public var onPendingSessionCount: (@MainActor @Sendable () async -> Int)?

    /// Called when this viewer submits a plugin response (iOS→Mac). The
    /// coordinator routes it to the owning plugin core's `deliverResponse`.
    /// Mirrors how `onCommand` routes inbound viewer messages up to the manager.
    public var onAgentResponseSubmission: (@Sendable (AgentResponseSubmissionMessage) async -> Void)?

    /// Called once the viewer becomes fully connected (E2EE up + peerHello
    /// validated), the same point session-state pushes become valid. The manager
    /// uses this to push the current plugin presentations on connect (spec §7.2).
    public var onViewerConnected: (@MainActor @Sendable () async -> Void)?

    /// Called once when this viewer becomes unavailable. The manager uses this
    /// to release only this viewer's terminal stream ownership.
    public var onViewerUnavailable: (@MainActor @Sendable () async -> Void)?

    // MARK: - Initialization

    /// Creates a new viewer connection.
    ///
    /// - Parameters:
    ///   - pairedViewer: The paired viewer configuration
    ///   - e2eeService: The E2EE service for this connection (pre-configured with partner key)
    ///   - pingIntervalSeconds: Seconds between keep-alive pings
    ///   - pongTimeoutSeconds: Seconds to wait for an inbound frame after a ping
    public init(
        pairedViewer: PairedViewer,
        e2eeService: E2EEService,
        pingIntervalSeconds: Int = 20,
        pongTimeoutSeconds: Int = 10,
        handshakeRetryInterval: Duration = .seconds(5)
    ) {
        self.id = pairedViewer.id
        self.pairedViewer = pairedViewer
        self.e2eeService = e2eeService
        self.pingIntervalSeconds = pingIntervalSeconds
        self.pongTimeoutSeconds = pongTimeoutSeconds
        self.handshakeRetryInterval = handshakeRetryInterval
        self.partnerPublicKey = pairedViewer.partnerPublicKey
        self.partnerPublicKeyId = pairedViewer.partnerPublicKeyId
        self.supportsStableAgentNotifications = pairedViewer.supportsStableAgentNotifications == true
    }

    package nonisolated static func canSendTerminalStream(
        relayConnected: Bool,
        viewerConnected: Bool
    ) -> Bool {
        relayConnected && viewerConnected
    }

    package var terminalSendQueueSnapshot: TerminalSendQueueSnapshot {
        guard let oldest = pendingSendEnqueuedAt.values.min() else { return .empty }
        return TerminalSendQueueSnapshot(
            depth: pendingSendEnqueuedAt.count,
            oldestWaitMilliseconds: Self.milliseconds(
                oldest.duration(to: ContinuousClock.now)
            )
        )
    }

    package nonisolated static func canCaptureBrowserFrame(_ queue: TerminalSendQueueSnapshot) -> Bool {
        queue.depth < 3 && queue.oldestWaitMilliseconds < 100
    }

    // MARK: - Connection Management

    /// Connect to this viewer via the relay server.
    ///
    /// - Parameters:
    ///   - serverURL: The relay server URL
    ///   - deviceId: This host's identifier
    ///   - deviceName: This host's display name
    ///   - username: Username of the host user
    ///   - publicKey: This host's public key (Base64)
    ///   - publicKeyId: This host's public key ID
    public func connect(
        serverURL: URL,
        deviceId: String,
        deviceName: String,
        username: String,
        publicKey: String,
        publicKeyId: String
    ) async {
        guard state != .connecting, !state.isConnected else {
            logger.warning("Already connected or connecting to viewer: \(viewerName)")
            return
        }

        self.serverURL = serverURL
        hostDeviceId = deviceId
        hostDeviceName = deviceName
        self.username = username
        self.publicKey = publicKey
        self.publicKeyId = publicKeyId
        relayAccessRestriction = nil
        shouldReconnect = true
        reconnectionAttempt = 0
        versionMismatch = nil

        // Establish E2EE session if we have partner's public key from pairing
        if !partnerPublicKey.isEmpty {
            await establishE2EEWithPartner(publicKey: partnerPublicKey, keyId: partnerPublicKeyId)
        }

        await performConnect()
    }

    /// Disconnect from the relay server
    public func disconnect() async {
        disconnectRevision &+= 1
        relayAccessRestriction = nil
        shouldReconnect = false
        reconnectionDelayTask?.cancel()
        reconnectionDelayTask = nil
        await cleanupConnection()
        await updateState(.disconnected)
    }

    /// Replace only this device's socket, retaining its pairing and tasks.
    public func reconnect() async {
        guard !reconnectingManually else { return }
        reconnectingManually = true
        defer { reconnectingManually = false }
        let revision = disconnectRevision &+ 1
        await disconnect()
        guard disconnectRevision == revision else { return }
        await enableReconnectAndRetry()
    }

    /// Immediately attempt to reconnect
    public func reconnectImmediately() async {
        if relayAccessRestriction != nil {
            await retryRelayAccessIfAvailable()
            return
        }
        guard shouldReconnect, !state.isConnected, state != .connecting else {
            return
        }

        logger.info("Reconnecting immediately to viewer: \(viewerName)")

        reconnectionDelayTask?.cancel()
        reconnectionDelayTask = nil
        reconnectionAttempt = 0

        await performConnect()
    }

    /// Re-enable reconnection after a terminal failure (e.g. version mismatch) and
    /// immediately attempt to reconnect.
    ///
    /// `handleVersionMismatch` sets `shouldReconnect = false` so the host stops
    /// retrying a broken handshake. E2E scenarios that "upgrade" the host and
    /// expect the connection to recover call this to flip the flag back on and
    /// kick a fresh `performConnect`.
    public func enableReconnectAndRetry() async {
        relayAccessRestriction = nil
        shouldReconnect = true
        reconnectionDelayTask?.cancel()
        reconnectionDelayTask = nil
        reconnectionAttempt = 0
        versionMismatch = nil

        guard !state.isConnected, state != .connecting else {
            return
        }

        logger.info("Re-enabling reconnection and retrying for viewer: \(viewerName)")
        await performConnect()
    }

    // MARK: - Sending Messages

    /// Send a high-frequency per-session state update to this viewer (encrypted,
    /// spec §7.2). The `AgentState` carries the open response form, so this is the
    /// single per-session push.
    public func sendAgentSessionStatus(
        sessionId: String,
        pluginId: String,
        state: AgentState,
        followUpState: AgentState? = nil,
        completionTurn: PluginWorkflowTurn? = nil,
        completionID: UUID? = nil,
        conversationID: String? = nil
    ) async {
        let states = followUpState.map { [state, $0] } ?? [state]
        await enqueueAgentSessionStatuses(
            sessionId: sessionId,
            pluginId: pluginId,
            states: states,
            completionTurn: completionTurn,
            completionID: completionID,
            conversationID: conversationID
        )?.value
    }

    /// Enqueues one or more per-session state updates synchronously on MainActor
    /// before any suspension so a locally handled `.doneWorking(summary)` → `.idle`
    /// pair stays contiguous in the encrypted send queue and cannot interleave
    /// with a subsequent `.working` turn.
    package static func makeAgentSessionStatusMessages(
        pairId: String,
        sessionId: String,
        pluginId: String,
        states: [AgentState],
        completionTurn: PluginWorkflowTurn? = nil,
        completionID: UUID? = nil,
        conversationID: String? = nil,
        timestamp: Date = Date()
    ) -> [AgentSessionStatusMessage] {
        states.map { state in
            let eventCompletionID: UUID? = if case .doneWorking = state {
                completionID
            } else {
                nil
            }
            return AgentSessionStatusMessage(
                pairId: pairId,
                sessionId: sessionId,
                pluginId: pluginId,
                state: state,
                timestamp: timestamp,
                completionTurn: completionTurn,
                completionID: eventCompletionID,
                conversationID: conversationID
            )
        }
    }

    package func enqueueAgentSessionStatuses(
        sessionId: String,
        pluginId: String,
        states: [AgentState],
        completionTurn: PluginWorkflowTurn? = nil,
        completionID: UUID? = nil,
        conversationID: String? = nil
    ) -> Task<Void, Never>? {
        guard state.isConnected, !states.isEmpty else {
            logger.debug("Not connected to \(viewerName), cannot send agent session status")
            return nil
        }
        agentStatusRevision &+= 1
        let messages = Self.makeAgentSessionStatusMessages(
            pairId: id,
            sessionId: sessionId,
            pluginId: pluginId,
            states: states,
            completionTurn: completionTurn,
            completionID: completionID,
            conversationID: conversationID,
            timestamp: Date()
        )
        let tasks = messages.map { enqueueEncrypted(.agentSessionStatus($0)) }
        return Task {
            for task in tasks {
                await task.value
            }
        }
    }

    /// Send an encrypted push notification with arbitrary title/body to this
    /// viewer. Used by `notification.create --push` so CLI-triggered alerts
    /// follow the same APNs path as Claude hook events. `action` carries the
    /// open-form context that makes the iOS notification actionable (#710).
    @discardableResult
    public func sendCustomPushNotification(
        title: String,
        subtitle: String? = nil,
        body: String,
        paneId: String?,
        action: NotificationActionContext? = nil,
        isQuestion: Bool? = nil,
        agentID: AgentID? = nil,
        eventType: String? = nil,
        orbiter: OrbiterNotificationTarget? = nil,
        workflow: AgentWorkflowNotificationTarget? = nil,
        schedule: AgentScheduleNotificationTarget? = nil,
        stableEventID: String? = nil,
        includeLiveNotification: Bool = true
    ) async -> Bool {
        guard state.isConnected else {
            logger.debug("Not connected to \(viewerName), cannot send custom push")
            return false
        }

        guard await e2eeService.isSessionEstablished else {
            logger.error("E2EE session not established, cannot send custom push")
            return false
        }

        let content = NotificationContent(
            title: title,
            subtitle: subtitle,
            body: body,
            eventType: eventType ?? (isQuestion == true ? "agent.question" : "cli.notify"),
            pairId: id,
            paneId: paneId,
            agentID: agentID,
            orbiter: orbiter,
            workflow: workflow,
            schedule: schedule,
            stableEventID: stableEventID,
            timestamp: Date(),
            action: action
        ).forPeer(supportsStableAgentNotifications: supportsStableAgentNotifications)
        do {
            let prepared = try await content.encryptedForPush { [e2eeService] in try await e2eeService.encrypt($0) }
            let content = prepared.content
            let badge = await onPendingSessionCount?()
            let payload = EncryptedPushPayload(
                encryptedContent: prepared.encryptedContent,
                pairId: id,
                badge: badge,
                silent: false
            )
            guard await send(.encryptedPush(payload)) else { return false }
            // Log the (pre-formatted, agent-blind) notification title so E2E
            // scenarios can tell individual Agent notifications apart.
            pushNotificationLog.logPushSent(content.title, content.paneId)
            // Mac Viewers receive desktop alerts over the live socket.
            // iOS does not display this message; its alerts arrive via APNs.
            if includeLiveNotification {
                _ = await sendAgentNotification(content, isQuestion: isQuestion)
            }
            return true
        } catch {
            logger.error("Failed to encrypt custom push notification: \(error)")
            return false
        }
    }

    /// Deliver a pre-baked desktop notification over the encrypted live
    /// WebSocket for Mac Viewers, alongside the independent iOS APNs delivery.
    @discardableResult
    private func sendAgentNotification(
        _ content: NotificationContent,
        isQuestion: Bool?
    ) async -> Bool {
        guard state.isConnected, isViewerConnected else { return false }
        let message = WebSocketMessage.agentNotification(
            AgentNotificationMessage(
                pairId: id,
                sessionId: content.paneId,
                title: content.title,
                subtitle: content.subtitle,
                body: content.body,
                timestamp: content.timestamp,
                action: content.action,
                isQuestion: isQuestion,
                agentID: content.agentID,
                eventType: content.eventType,
                orbiter: content.orbiter,
                workflow: content.workflow,
                schedule: content.schedule,
                stableEventID: content.stableEventID
            )
        )
        return await withCheckedContinuation { continuation in
            _ = enqueueEncrypted(message, onSent: { continuation.resume(returning: $0) })
        }
    }

    package func sendWorkflowLiveNotification(_ event: AgentWorkflowNotification) async -> Bool {
        await sendAgentNotification(.init(
            title: event.title, subtitle: event.subtitle, body: event.body, eventType: event.eventType,
            pairId: id, paneId: event.paneID, agentID: event.agentID, workflow: event.target, action: event.action
        ).forPeer(supportsStableAgentNotifications: supportsStableAgentNotifications), isQuestion: nil)
    }

    /// Send a badge-only APNs push — no banner, sound, background wake or
    /// Notification Service Extension. Used when
    /// the host clears a session from the "needs attention" state so the iOS
    /// badge tracks the new lower count.
    public func sendBadgeUpdate(badge: Int) async {
        guard state.isConnected else {
            logger.debug("Not connected to \(viewerName), cannot send badge update")
            return
        }

        guard await e2eeService.isSessionEstablished else {
            logger.error("E2EE session not established, cannot send badge update")
            return
        }

        // Encrypt a placeholder content so the wire shape matches event pushes.
        // The Notification Service Extension never runs for silent pushes, so
        // the receiver only consumes the unencrypted `badge` field.
        let content = NotificationContent(
            title: "",
            body: "",
            eventType: "badge.update",
            pairId: id,
            paneId: nil,
            timestamp: Date()
        )

        do {
            let encryptedContent = try await e2eeService.encrypt(content)
            let payload = EncryptedPushPayload(
                encryptedContent: encryptedContent,
                pairId: id,
                badge: badge,
                silent: true
            )
            await send(.encryptedPush(payload))
            pushNotificationLog.logPushSent("badge.update", nil)
        } catch {
            logger.error("Failed to encrypt badge update: \(error)")
        }
    }

    /// Send terminal stream data to viewer (encrypted)
    public func sendTerminalStream(_ streamMessage: TerminalStreamMessage) async {
        await enqueueTerminalStream(streamMessage)?.value
    }

    package func sendBrowserAudio(_ message: RemoteBrowserAudio) async {
        // Each page has one sender and a bounded audio backlog. A brief terminal
        // burst must not discard otherwise valid audio at this shared boundary.
        guard !Task.isCancelled, state.isConnected, isViewerConnected, message.isValid else { return }
        await enqueueEncrypted(.browserAudio(message)).value
    }

    /// Admit bytes before the caller suspends; fan-out tasks must only await delivery.
    package func enqueueTerminalStream(_ streamMessage: TerminalStreamMessage) -> Task<Void, Never>? {
        guard
            Self.canSendTerminalStream(
                relayConnected: state.isConnected,
                viewerConnected: isViewerConnected
            ) else {
            return nil
        }

        let message = WebSocketMessage.terminalStream(streamMessage)
        return enqueueEncrypted(message)
    }

    /// Send this host's peerHello to the viewer once the E2EE session is up.
    /// Called right after establishing E2EE on `.viewerConnected`.
    private func sendPeerHello() async {
        let generation = connectionGeneration.current
        let hello = PeerHelloMessage(
            appVersion: VersionCompatibility.currentAppVersion,
            minRequiredPartnerVersion: VersionCompatibility.minRequiredViewerVersion,
            quickPhraseSync: quickPhraseSync?.offer,
            supportsEgressGateway: true
        )
        logger.info(
            "Sending peerHello to viewer",
            metadata: [
                "appVersion": "\(hello.appVersion)",
                "minRequiredPartnerVersion": "\(hello.minRequiredPartnerVersion)",
            ]
        )
        await sendEncrypted(.peerHello(hello))
        if connectionGeneration.isCurrent(generation), state.isConnected {
            localTransportHelloSent = true
            await updateTerminalConnectionCapabilities()
            quickPhraseSync?.didSendHello()
        }
    }

    /// Proactively push current session state to viewer
    public func pushSessionState(_ snapshot: SessionStateMessage? = nil) async {
        await enqueueSessionState(snapshot).value
    }

    package func enqueueSessionState(_ snapshot: SessionStateMessage? = nil) -> Task<Void, Never> {
        statePushRequested = true
        pendingStateSnapshot = snapshot
        pendingStateSnapshotStatusRevision = snapshot == nil ? nil : agentStatusRevision
        if let statePush {
            return statePush
        }
        let generation = connectionGeneration.current
        let push = Task { [weak self] in
            guard let self else { return }
            repeat {
                statePushRequested = false
                guard state.isConnected, isViewerConnected, connectionGeneration.isCurrent(generation) else { break }
                let snapshot = pendingStateSnapshot
                let snapshotStatusRevision = pendingStateSnapshotStatusRevision
                pendingStateSnapshot = nil
                pendingStateSnapshotStatusRevision = nil
                let statusRevisionBeforeBuild = agentStatusRevision
                let state: SessionStateMessage?
                if let snapshot, snapshotStatusRevision == statusRevisionBeforeBuild {
                    state = snapshot
                } else {
                    state = await onSessionStateRequest?()
                }
                guard connectionGeneration.isCurrent(generation), let state else { break }
                if agentStatusRevision != statusRevisionBeforeBuild {
                    // A newer incremental status was enqueued while this snapshot was
                    // being built; discard the stale snapshot and rebuild fresh.
                    statePushRequested = true
                    continue
                }
                await sendEncrypted(.sessionState(state.withPairId(id)))
            } while
                statePushRequested && !Task.isCancelled
            if connectionGeneration.isCurrent(generation) {
                statePush = nil
            }
        }
        statePush = push
        return push
    }

    /// Push the complete enabled-plugin presentation set to this viewer
    /// (encrypted). Sent on viewer connect and on enable/disable; always the
    /// complete set (spec §7.2/§7.3).
    public func sendPluginPresentations(_ presentations: [PluginPresentation]) async {
        guard state.isConnected else {
            logger.debug("Not connected to \(viewerName), cannot send plugin presentations")
            return
        }

        let message = WebSocketMessage.pluginPresentations(
            PluginPresentationsMessage(pairId: id, presentations: presentations)
        )
        await sendEncrypted(message)
    }

    // MARK: - Private Connection Methods

    private var registrationMessage: WebSocketMessage {
        .registerHost(.init(
            pairId: id, deviceId: hostDeviceId, deviceName: hostDeviceName,
            publicKey: publicKey, publicKeyId: publicKeyId, username: username
        ))
    }

    private func startHandshakeRecovery() {
        if state.isConnected, isViewerConnected {
            handshakeRecovery.cancel()
            return
        }
        guard shouldReconnect, state.isConnected || state == .connecting, let socket = webSocketTask else { return }
        let generation = connectionGeneration.current
        handshakeRecovery.start(interval: handshakeRetryInterval) { [weak self, weak socket] attempt in
            guard
                let self, let socket, !Task.isCancelled, self.shouldReconnect,
                self.state == .connecting || (self.state.isConnected && !self.isViewerConnected),
                self.webSocketTask === socket, self.connectionGeneration.isCurrent(generation)
            else { return }
            if attempt == 3 {
                // Stored pairing keys alone do not establish peer presence.
                guard self.state == .connecting || self.peerConnection != nil else { return }
                self.logger.warning("Viewer handshake timed out; replacing this Relay connection")
                await self.handleDisconnection(failedTask: socket)
                return
            }
            guard await self.send(self.registrationMessage, generation: generation) else { return }
            guard !Task.isCancelled, self.webSocketTask === socket, self.connectionGeneration.isCurrent(generation) else { return }
            await self.sendPeerHello()
        }
    }

    private func performConnect() async {
        if let connectionCleanup {
            await connectionCleanup.value
        }
        guard state != .connecting, !state.isConnected else {
            return
        }

        guard let serverURL else {
            logger.error("Missing server URL")
            await updateState(.error("Missing server URL"))
            return
        }

        await updateState(.connecting)

        // Build WebSocket URL with query parameters
        var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false)

        var path = components?.path ?? ""
        if !path.hasSuffix("/api/ws") {
            if path.hasSuffix("/") {
                path += "api/ws"
            } else {
                path += "/api/ws"
            }
        }
        components?.path = path

        components?.queryItems = [
            URLQueryItem(name: "pairId", value: id),
            URLQueryItem(name: "deviceType", value: "host"),
            URLQueryItem(name: "deviceId", value: hostDeviceId),
            // Report our version so the relay's optional minimum-client-version
            // gate (issue #659) can refuse an out-of-date client on connect.
            URLQueryItem(name: "clientVersion", value: VersionCompatibility.currentAppVersion),
        ]

        guard let wsURL = components?.url else {
            logger.error("Failed to build WebSocket URL")
            await updateState(.error("Invalid server URL"))
            return
        }

        logger.info("Connecting to relay server for viewer: \(viewerName)", metadata: ["url": "\(wsURL)"])

        let session = URLSession(configuration: .default)
        urlSession = session

        var request = URLRequest(url: wsURL)
        let credentialGeneration = connectionGeneration.current
        do {
            @Dependency(RelayCredentials.self) var credentials
            try await credentials.authorize(&request, server: serverURL.absoluteString, pairID: id, role: "host")
        } catch {
            await updateState(.error(error.localizedDescription))
            return
        }
        guard connectionGeneration.isCurrent(credentialGeneration) else { return }
        // Retired socket actors can finish cleanup after a reconnect. Their
        // credits, decoder and failure callback must never belong to this socket.
        peerTransport = RelayPeerTransport()
        let task = session.webSocketTask(with: request)
        webSocketTask = task
        task.resume()

        if let terminalRuntime, let terminalExecutor {
            let connection = HostTerminalConnection(
                socket: task,
                crypto: e2eeService,
                transport: peerTransport,
                viewerID: id,
                streams: terminalRuntime,
                executor: terminalExecutor,
                egressGateway: egressGateway,
                pingInterval: pingIntervalSeconds,
                pongTimeout: pongTimeoutSeconds,
                deliver: { [weak self, weak task] message, epoch, deadline, receivedAt in
                    guard let self, let task, self.webSocketTask === task else { return }
                    self.awaitingPong = false
                    self.terminalMessageEpoch = epoch
                    await self.handleWebSocketMessage(message, receivedAt: receivedAt, admittedReadDeadline: deadline)
                },
                deliverDirectory: { [weak self, weak task] command, spec, epoch, deadline in
                    guard
                        let self, let task,
                        self.webSocketTask === task,
                        self.isViewerConnected,
                        self.terminalMessageEpoch == epoch
                    else { return }
                    self.awaitingPong = false
                    await self.handleDirectoryListingCommand(command, spec: spec, admittedReadDeadline: deadline)
                },
                failed: { [weak self, weak task] in
                    guard let self, let task else { return }
                    await self.handleDisconnection(failedTask: task)
                },
                fitCommitted: { [weak self] in await self?.onTerminalLayoutChanged?() },
                selectionCommitted: { [weak self] in await self?.onTerminalSelectionChanged?() }
            )
            terminalConnection = connection
            await terminalConnections?.register(connection, viewerID: id)
            receiveTask = Task { await connection.receive() }
        } else {
            receiveTask = Task { [weak self] in await self?.receiveMessages(using: task) }
        }

        // Send registration message
        let registerMessage = registrationMessage
        startHandshakeRecovery()
        guard await send(registerMessage) else { return }

        let generation = connectionGeneration.current

        // Retry registration if the server's async WebSocket handler wasn't ready.
        // On localhost, the client can send registerHost before the server's
        // onUpgrade Task is scheduled, causing the frame to be silently dropped.
        registrationRetryTask = Task { [weak self] in
            for attempt in 1...3 {
                try? await Task.sleep(for: .seconds(2))
                guard
                    !Task.isCancelled,
                    let self,
                    self.connectionGeneration.isCurrent(generation),
                    self.state == .connecting
                else { return }
                self.logger.info("Registration not confirmed, resending registerHost (attempt \(attempt))")
                guard await self.send(registerMessage, generation: generation) else { return }
            }
        }
    }

    private func updateTerminalConnectionCapabilities() async {
        let transportReady = relaySupportsTransport && peerSupportsTransport && localTransportHelloSent
        let binaryReady = transportReady && peerSupportsBinaryAttachments
        let egressReady = isViewerConnected && binaryReady && peerSupportsEgressClient && egressGateway != nil

        var egressChannel: EgressInboundChannel<EgressTunnelMessage>?
        if egressReady, let egressGateway {
            let negotiated = RelayTransportConfig.negotiate(
                relay: relaySupportsTransport ? relayTransportConfig : nil,
                peerMaxChunkBytes: peerSupportsTransport ? peerMaxTransportChunkBytes : nil
            )
            let chunkBytes = negotiated.chunkBytes >= RelayTransportConfig.maximumChunkBytes
                ? EgressLimits.expandedChunkBytes
                : EgressLimits.defaultChunkBytes
            let authorized = egressAuthorizationProvider?(partnerPublicKey, partnerPublicKeyId) ?? false

            if let terminalConnection, let epoch = terminalMessageEpoch {
                activeEgressGatewayEpoch = epoch
                let channel = await egressGateway.attachViewer(
                    viewerID: id,
                    epoch: epoch,
                    authorized: authorized,
                    maxChunkBytes: chunkBytes,
                    publishPolicy: false,
                    send: { [weak terminalConnection] message, expectedEpoch in
                        guard let terminalConnection else { return false }
                        guard await terminalConnection.currentEpoch == expectedEpoch else { return false }
                        return await terminalConnection.sendEncrypted(.egressTunnel(message))
                    }
                )
                egressChannel = channel
            } else {
                let epoch = fallbackEgressEpoch
                activeEgressGatewayEpoch = epoch
                let generation = connectionGeneration.current
                let channel = await egressGateway.attachViewer(
                    viewerID: id,
                    epoch: epoch,
                    authorized: authorized,
                    maxChunkBytes: chunkBytes,
                    publishPolicy: false,
                    send: { [weak self] message, expectedEpoch in
                        guard let self else { return false }
                        return await self.sendFallbackEgressMessage(message, expectedEpoch: expectedEpoch, expectedGeneration: generation)
                    }
                )
                fallbackEgressChannel = channel
                egressChannel = channel
            }
        } else {
            fallbackEgressChannel = nil
            if let oldEpoch = activeEgressGatewayEpoch {
                activeEgressGatewayEpoch = nil
                await egressGateway?.resetViewer(viewerID: id, expectedEpoch: oldEpoch)
            }
        }

        await terminalConnection?.configure(
            ready: isViewerConnected,
            transport: transportReady,
            binaryAttachments: binaryReady,
            egressEnabled: egressReady,
            egressChannel: egressChannel,
            peer: peerConnection,
            expectedEpoch: terminalMessageEpoch
        )

        if egressReady, let egressGateway {
            await egressGateway.publishPolicyUpdate(viewerID: id)
        }
    }

    private func sendFallbackEgressMessage(
        _ message: EgressTunnelMessage,
        expectedEpoch: UUID,
        expectedGeneration: UInt64
    ) async -> Bool {
        guard
            connectionGeneration.isCurrent(expectedGeneration),
            fallbackEgressEpoch == expectedEpoch,
            canUseEgressTunnelTransport
        else { return false }
        final class DeliveredBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false

            func set(_ newValue: Bool) {
                lock.withLock { value = newValue }
            }

            func get() -> Bool {
                lock.withLock { value }
            }
        }
        let delivered = DeliveredBox()
        await enqueueEncrypted(.egressTunnel(message), isValid: { [weak self] in
            guard let self else { return false }
            return self.connectionGeneration.isCurrent(expectedGeneration)
                && self.fallbackEgressEpoch == expectedEpoch
                && self.canUseEgressTunnelTransport
        }, onSent: { sent in
            delivered.set(sent)
        }).value
        return delivered.get()
    }

    private func receiveMessages(using task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            guard webSocketTask === task else { break }

            do {
                let message = try await task.receive()
                await handleMessage(message)
            } catch {
                if !Task.isCancelled {
                    logger.error("WebSocket receive error for \(viewerName): \(error)")
                    await handleDisconnection(failedTask: task)
                }
                break
            }
        }
    }

    private func handleMessage(_ message: URLSessionWebSocketTask.Message) async {
        let receivedAt = ContinuousClock.now
        // Any inbound frame proves the socket is alive; clear the keep-alive watchdog.
        awaitingPong = false

        let data: Data
        switch message {
        case let .string(text):
            data = Data(text.utf8)
        case let .data(messageData):
            data = messageData
        @unknown default:
            logger.warning("Unknown message type received")
            return
        }

        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if RelayTransportFrame.recognizes(data) {
                let frame = try RelayTransportFrame(decoding: data, maxChunkBytes: RelayTransportConfig.maximumChunkBytes)
                if frame.isAcknowledgement {
                    _ = try await peerTransport.receive(data)
                } else {
                    guard
                        messageInbox.enqueue(bytes: data.count, handle: { [weak self] in
                            guard let self else { return }
                            do {
                                guard self.relaySupportsTransport else { throw RelayTransportError.invalidFrame }
                                if let assembled = try await self.peerTransport.receive(data) {
                                    await self.handleWebSocketMessage(assembled, receivedAt: receivedAt)
                                }
                            } catch {
                                self.logger.error("Invalid Relay transport frame: \(error)")
                                if let socket = self.webSocketTask {
                                    await self.handleDisconnection(failedTask: socket)
                                }
                            }
                        }) else {
                        if let socket = webSocketTask {
                            await handleDisconnection(failedTask: socket)
                        }
                        return
                    }
                }
                return
            }
            let wsMessage = try decoder.decode(WebSocketMessage.self, from: data)
            let size: Int
            if case let .encrypted(envelope) = wsMessage {
                size = envelope.payload.ciphertext.count
            } else {
                size = data.count
            }
            guard
                messageInbox.enqueue(wsMessage, bytes: size, handle: { [weak self] message in
                    await self?.handleWebSocketMessage(message, receivedAt: receivedAt)
                }) else {
                if let task = webSocketTask {
                    await handleDisconnection(failedTask: task)
                }
                return
            }
        } catch {
            logger.error("Failed to decode WebSocket message: \(error)")
        }
    }

    private func handleDirectoryListingCommand(
        _ command: CommandMessage,
        spec: ListRoomDirectories,
        admittedReadDeadline: ContinuousClock.Instant?
    ) async {
        guard let onCommand else { return }
        let generation = connectionGeneration.current
        let effectiveDeadline = admittedReadDeadline ?? command.readDeadline ?? (ContinuousClock.now + .seconds(30))
        let replyIsCurrent: @MainActor () -> Bool = { ContinuousClock.now < effectiveDeadline }
        if
            !directoryRequests.enqueue(
                command,
                spec: spec,
                deadline: effectiveDeadline,
                execute: { command in
                    guard !Task.isCancelled else { return nil }
                    return await onCommand(command)
                },
                reply: { [weak self] response in
                    guard let self, self.connectionGeneration.isCurrent(generation), replyIsCurrent() else { return }
                    await self.enqueueEncrypted(.commandResponse(response), isValid: replyIsCurrent).value
                }
            ) {
            await enqueueEncrypted(
                .commandResponse(.failure(for: command.id, error: FileBrowserLimits.busyError)),
                isValid: replyIsCurrent
            ).value
        }
    }

    private func handleWebSocketMessage(_ message: WebSocketMessage, receivedAt: ContinuousClock.Instant, admittedReadDeadline: ContinuousClock.Instant? = nil) async {
        let generation = connectionGeneration.current
        // Decrypt encrypted messages first
        let decryptedMessage: WebSocketMessage
        if case .encrypted = message {
            do {
                decryptedMessage = try await peerTransport.decrypt(message, using: e2eeService)
                logger.trace("Decrypted message", metadata: ["type": "\(decryptedMessage.messageType)"])
            } catch {
                logger.error("Failed to decrypt message: \(error)")
                return
            }
        } else {
            decryptedMessage = message
        }

        switch decryptedMessage {
        case let .hostRegistered(response):
            relaySupportsTransport = response.relayTransportVersion == RelayTransportFrame.version
            relayTransportConfig = response.relayTransportConfig
            await applyNegotiatedTransportConfig()
            guard connectionGeneration.isCurrent(generation) else { return }
            registrationRetryTask?.cancel()
            registrationRetryTask = nil

            if response.success {
                logger.info("Successfully registered with relay server for viewer: \(viewerName)")

                reconnectionAttempt = 0
                await updateState(.connected)
                connectedViewerDeviceName = response.viewerDeviceName
                startHandshakeRecovery()

                // Registration is the point at which this socket becomes live.
                // Starting earlier while state is `.connecting` makes pingLoop
                // exit immediately and leaves half-open sockets undetected.
                pingTask?.cancel()
                if state.isConnected, terminalConnection == nil, let task = webSocketTask {
                    pingTask = Task { [weak self] in
                        await self?.pingLoop(using: task)
                    }
                }

                // Persist the viewer name to settings so the UI shows the user's
                // chosen device name instead of the placeholder from initial pairing.
                if let viewerDeviceName = response.viewerDeviceName {
                    await onPartnerDeviceNameReceived?(viewerDeviceName)
                }
                // `isViewerConnected` is deliberately NOT set here — it's flipped to
                // true only after the viewer's peerHello arrives and passes the
                // compatibility check. Setting it eagerly would surface the peer as
                // "Connected" in the UI during the handshake window, before we know
                // whether versions are compatible.

                // Establish E2EE session if viewer is connected and we have their public key.
                // The relay also fires `.viewerConnected` in this case, which re-establishes
                // E2EE and drives the peerHello handshake.
                if
                    let viewerPublicKey = response.viewerPublicKey,
                    let viewerPublicKeyId = response.viewerPublicKeyId {
                    await establishE2EEWithPartner(publicKey: viewerPublicKey, keyId: viewerPublicKeyId)
                }
            } else {
                logger.error("Registration failed: \(response.error ?? "Unknown error")")
                await updateState(.error(response.error ?? "Registration failed"))
                await disconnect()
            }

        case let .command(command):
            let readDeadline = admittedReadDeadline ?? command.readDeadline
            let replyIsCurrent: @MainActor () -> Bool = { readDeadline.map { ContinuousClock.now < $0 } ?? true }
            let isPreviewFrame: Bool? = switch command.command {
            case let .browseBrowser(request): request.operation == .frame || request.operation == .extensions(.frame)
            case .browseSimulator: true
            case .resourceTab,
                 .openPaneSimulator,
                 .closeSimulator,
                 .controlSimulator: false
            default: nil
            }
            if let isPreviewFrame, let onCommand {
                // Frames are disposable; terminal output and ordered input are not.
                let queue = if let terminalConnection {
                    await terminalConnection.queueSnapshot()
                } else {
                    terminalSendQueueSnapshot
                }
                if isPreviewFrame, !Self.canCaptureBrowserFrame(queue) {
                    await sendEncrypted(.commandResponse(.failure(for: command.id, error: "Preview paused while the connection catches up.")))
                    return
                }
                let generation = connectionGeneration.current
                if
                    !browserRequests.enqueue(command, execute: { command in
                        guard replyIsCurrent() else { return nil }
                        return await onCommand(command)
                    }, reply: { [weak self] response in
                        guard let self, self.connectionGeneration.isCurrent(generation) else { return }
                        await self.enqueueEncrypted(.commandResponse(response.omittingUnchangedRead(for: command)), isValid: replyIsCurrent).value
                    }) {
                    await sendEncrypted(.commandResponse(.failure(for: command.id, error: "Too many preview requests.")))
                }
                return
            }
            if case let .listSessionDirectories(spec) = command.command {
                await handleDirectoryListingCommand(command, spec: spec, admittedReadDeadline: readDeadline)
                return
            }
            if command.command.usesFileRequestQueue, let onCommand {
                let generation = connectionGeneration.current
                let uploads = fileUploads
                if
                    !fileRequests.enqueue(command, execute: { command in
                        guard replyIsCurrent() else { return nil }
                        if case let .browseFiles(spec) = command.command, case let .upload(operation) = spec.operation {
                            do {
                                let response = try await uploads.request(operation)
                                if case .finish = operation {
                                    let paneID = command.paneId
                                    let resourceSessionID = spec.resourceSessionID
                                    Task { @MainActor [weak self] in
                                        self?.onFileUploadFinished?(paneID, resourceSessionID)
                                    }
                                }
                                return CommandResponseMessage(commandId: command.id, success: true, fileBrowser: response)
                            } catch { return .failure(for: command.id, error: error.localizedDescription) }
                        }
                        if case let .manageAgentChat(request) = command.command, case .navigate = request.operation {
                            return await AgentWorkflowInputGate.$receivedAt.withValue(receivedAt) { await onCommand(command) }
                        }
                        return await onCommand(command)
                    }, reply: { [weak self] response in
                        guard let self, self.connectionGeneration.isCurrent(generation) else { return }
                        await self.enqueueEncrypted(.commandResponse(response.omittingUnchangedRead(for: command)), isValid: replyIsCurrent).value
                    }) {
                    await sendEncrypted(.commandResponse(.failure(for: command.id, error: FileBrowserLimits.busyError)))
                }
                return
            }
            let logType = command.command.diagnosticDescription
            logger.info("Received command from viewer", metadata: ["type": "\(logType)"])
            if let onCommand {
                // Acknowledged terminal actions still share the keyboard FIFO.
                let isTerminalInput = switch command.command {
                case .sendKeystroke,
                     .cancelOperation,
                     .pasteTerminalText,
                     .expandCodexQuestions: true
                default: !command.command.requiresResponse
                }
                if !isTerminalInput {
                    let started = ContinuousClock.now
                    let response: CommandResponseMessage?
                    if case .sendDroppedFiles = command.command {
                        response = await AgentWorkflowInputGate.$receivedAt.withValue(receivedAt) { await onCommand(command) }
                    } else {
                        response = await onCommand(command)
                    }
                    if case .setSharedTerminalLayout = command.command {
                        HostTerminalRequestMetrics.record(command, stage: "execution", since: started)
                    }
                    if let response {
                        let replying = ContinuousClock.now
                        await sendEncrypted(.commandResponse(response))
                        if case .setSharedTerminalLayout = command.command {
                            HostTerminalRequestMetrics.record(command, stage: "replyForwarded", since: replying)
                        }
                    }
                } else {
                    // Ordered input: chain on the previous task so commands
                    // execute in the order they arrive on the WebSocket.
                    // Without this, concurrent unstructured Tasks can reach the
                    // TmuxCommandExecutor actor out of order, reordering keystrokes.
                    let handler = onCommand
                    let previous = pendingInputCommand
                    let generation = connectionGeneration.current
                    let queuedAt = ContinuousClock.now
                    let admitted = terminalExecutor?.admitTerminalInput(command, receivedAt: receivedAt) ?? true
                    pendingInputCommand = Task { [weak self] in
                        _ = await previous?.value
                        guard
                            !Task.isCancelled,
                            let self,
                            self.connectionGeneration.isCurrent(generation),
                            self.isViewerConnected
                        else { return }
                        if case .sendRawInput = command.command {
                            TerminalTransportMetrics.shared.recordDuration(.rawInputQueueWait, since: queuedAt)
                        }
                        // A connection without the dedicated terminal runtime
                        // reaches its tmux gate only inside the callback.
                        let response: CommandResponseMessage? = if admitted {
                            await AgentWorkflowInputGate.$receivedAt.withValue(receivedAt) { await handler(command) }
                        } else {
                            .failure(for: command.id, error: AgentWorkflowInputGate.rejectedInput.localizedDescription)
                        }
                        if let response, command.command.requiresResponse {
                            await self.sendEncrypted(.commandResponse(response))
                        }
                    }
                }
            }

        case let .agentResponseSubmission(submission):
            logger.info(
                "Received plugin response submission from viewer",
                metadata: ["pluginId": "\(submission.pluginId)", "requestId": "\(submission.requestId)"]
            )
            await onAgentResponseSubmission?(submission)

        case let .viewerConnected(connectedMessage):
            logger.info("Viewer device connected")

            if peerConnection == nil {
                handshakeRecovery.cancel()
            }
            let sameConnection = connectedMessage.isSameConnection(as: peerConnection)
            if peerConnection?.connectionID != nil, !sameConnection {
                await markViewerUnavailableAndInvalidateWork()
            }
            peerConnection = connectedMessage
            startHandshakeRecovery()

            // Persist the viewer name to settings if the relay included one,
            // so a renamed iOS device propagates to the macOS UI.
            if let deviceName = connectedMessage.deviceName {
                connectedViewerDeviceName = deviceName
                await onPartnerDeviceNameReceived?(deviceName)
            }

            if sameConnection, isViewerConnected {
                await sendPeerHello()
                return
            }

            // `isViewerConnected` stays false until peerHello validation succeeds —
            // see `.peerHello` below. Keeping the flag off during the handshake
            // window prevents the UI from flashing "Connected" on mismatch.

            // Establish E2EE, then send peerHello. The viewer will reply with its own
            // peerHello; both sides validate versions peer-to-peer and disconnect on
            // mismatch. Session state is pushed when the viewer requests it after
            // completing its own peerHello validation.
            if
                await establishE2EEWithPartner(
                    publicKey: connectedMessage.publicKey,
                    keyId: connectedMessage.publicKeyId
                ) {
                await sendPeerHello()
            }

        case let .peerHello(peerHello):
            logger.info(
                "Received peerHello from viewer",
                metadata: ["appVersion": "\(peerHello.appVersion)"]
            )
            if
                let mismatch = VersionCompatibility.checkCompatibility(
                    partnerAppVersion: peerHello.appVersion,
                    partnerMinRequiredOurVersion: peerHello.minRequiredPartnerVersion,
                    partnerRole: .viewer
                ) {
                await handleVersionMismatch(mismatch)
            } else {
                // Compatible — now safe to surface the viewer as connected; the
                // session-state push will fire when the viewer requests it.
                isViewerConnected = true
                startHandshakeRecovery()
                if case .encrypted = message, connectionGeneration.isCurrent(generation) {
                    peerSupportsTransport = peerHello.relayTransportVersion == RelayTransportFrame.version
                    peerMaxTransportChunkBytes = peerHello.maxRelayTransportChunkBytes
                    peerSupportsBinaryAttachments = peerHello.supportsBinaryAttachments == true
                    peerSupportsEgressClient = peerHello.supportsEgressClient == true
                    onEgressClientCapabilityReceived?(peerSupportsEgressClient, partnerPublicKey, partnerPublicKeyId)
                    supportsStableAgentNotifications = peerHello.supportsStableAgentNotifications == true
                    onStableAgentNotificationsReceived?(supportsStableAgentNotifications, partnerPublicKey, partnerPublicKeyId)
                    quickPhraseSync?.receiveHello(peerHello.quickPhraseSync)
                }
                await applyNegotiatedTransportConfig()
                guard connectionGeneration.isCurrent(generation) else { return }
                // Push the current plugin presentations now that the viewer is
                // ready to receive (the session-state push is still pull-based).
                await updateTerminalConnectionCapabilities()
                await onViewerConnected?()
            }

        case let .quickPhraseSync(payload):
            guard case .encrypted = message, isViewerConnected, connectionGeneration.isCurrent(generation) else { return }
            quickPhraseSync?.receive(payload)

        case let .egressTunnel(egress):
            guard case .encrypted = message, canUseEgressTunnelTransport, connectionGeneration.isCurrent(generation) else { return }
            if let channel = fallbackEgressChannel, !channel.enqueue(egress) {
                let targetID = id
                let epoch = fallbackEgressEpoch
                Task { [egressGateway] in
                    await egressGateway?.resetViewer(viewerID: targetID, expectedEpoch: epoch, reason: .protocolError)
                }
            }

        case .viewerDisconnected:
            logger.info("Viewer device disconnected")
            await markViewerUnavailableAndInvalidateWork()

        case .unpaired:
            logger.info("Pairing removed by the other side")
            shouldReconnect = false
            supportsStableAgentNotifications = false
            await cleanupConnection()
            await updateState(.disconnected)
            await onUnpaired?()

        case .requestSessionState:
            await peerTransport.forceFullState()
            logger.info("Viewer requested session state")
            _ = enqueueSessionState()

        case .ping:
            await send(.pong)

        case .pong:
            break

        case let .relayTransportConfig(config):
            guard relaySupportsTransport, connectionGeneration.isCurrent(generation) else { return }
            relayTransportConfig = config
            await applyNegotiatedTransportConfig()

        case let .roomsChanged(change):
            guard connectionGeneration.isCurrent(generation) else { return }
            onRoomsChanged?(change.revision)

        case let .error(errorMessage):
            if let failure = errorMessage.relayAccess {
                shouldReconnect = false
                await cleanupConnection()
                await updateState(.error(failure.message))
                relayAccessRestriction = failure
                scheduleRelayAccessRecovery(failure)
            } else if errorMessage.code == ErrorMessage.invalidPairCode {
                logger.info("Received INVALID_PAIR error, treating as unpair")
                shouldReconnect = false
                await cleanupConnection()
                await updateState(.disconnected)
                await onUnpaired?()
            } else if errorMessage.code == ErrorMessage.clientTooOldCode {
                // The relay's server-side version gate refused us (issue #659).
                // Stop reconnecting and KEEP the message visible: `disconnect()`
                // would reset the state to `.disconnected` and hide the "please
                // update" text. Mirrors `handleVersionMismatch`'s terminal handling.
                logger.error("Relay rejected our version: \(errorMessage.message)")
                shouldReconnect = false
                await cleanupConnection()
                await updateState(.error(errorMessage.message))
            } else {
                logger.error("Server error: \(errorMessage.message)")
                if errorMessage.code == ErrorMessage.subscriptionRequiredCode {
                    await onSubscriptionRequired?()
                }
                if !errorMessage.recoverable {
                    await updateState(.error(errorMessage.message))
                    await disconnect()
                }
            }

        default:
            logger.debug("Received unhandled message type")
        }
    }

    private func scheduleRelayAccessRecovery(_ failure: RelayAccessFailure) {
        guard RelayAccessRecovery.canPoll(failure) else { return }
        reconnectionDelayTask?.cancel()
        reconnectionDelayTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
                guard let self, self.relayAccessRestriction == failure else { return }
                await self.retryRelayAccessIfAvailable()
            }
        }
    }

    private func retryRelayAccessIfAvailable() async {
        guard let failure = relayAccessRestriction, RelayAccessRecovery.canPoll(failure), let serverURL else { return }
        let generation = connectionGeneration.current
        do {
            @Dependency(RelayAccessClient.self) var access
            let status = try await access.status(serverURL.absoluteString, id, "host")
            guard
                connectionGeneration.isCurrent(generation), relayAccessRestriction == failure,
                RelayAccessRecovery.canResume(failure, status: status) else { return }
            reconnectionDelayTask?.cancel()
            reconnectionDelayTask = nil
            await enableReconnectAndRetry()
        } catch {
            logger.debug("Relay quota recovery check failed: \(error)")
        }
    }

    // MARK: - Version Compatibility

    /// Handles a detected version mismatch by stopping reconnects and surfacing an error.
    /// The mismatch itself is computed by `VersionCompatibility.checkCompatibility`;
    /// only the user-facing messaging and state transition are host-specific.
    private func handleVersionMismatch(_ mismatch: VersionCompatibility.VersionMismatch) async {
        let message: String
        switch mismatch {
        case let .weAreTooOld(required):
            message = "This Mac app is out of date. Viewer \(viewerName) requires version \(required) or later. Please update."
        case let .partnerTooOld(partnerVersion):
            let versionText = partnerVersion.isEmpty ? "an older version" : "version \(partnerVersion)"
            message = "Viewer \(viewerName) is running \(versionText) and cannot connect. Please update the viewer app."
        }

        logger.error("Version mismatch with viewer \(viewerName): \(message)")
        shouldReconnect = false
        versionMismatch = mismatch
        await cleanupConnection()
        await updateState(.error(message))
    }

    /// Establish an E2EE session with the partner's public key.
    ///
    /// Updates local state and notifies via callback on success.
    ///
    /// - Parameters:
    ///   - publicKey: Base64-encoded public key
    ///   - keyId: Public key identifier
    /// - Returns: Whether the session was established successfully
    @discardableResult
    private func establishE2EEWithPartner(publicKey: String, keyId: String) async -> Bool {
        if publicKey != partnerPublicKey || keyId != partnerPublicKeyId {
            supportsStableAgentNotifications = false
            peerSupportsEgressClient = false
        }
        guard let keyData = Data(base64Encoded: publicKey) else {
            logger.error("Failed to decode partner public key from base64")
            return false
        }

        do {
            try await e2eeService.establishSession(
                partnerPublicKey: keyData,
                partnerKeyId: keyId,
                pairId: id
            )
            partnerPublicKey = publicKey
            partnerPublicKeyId = keyId
            logger.info("E2EE session established with viewer")

            if let onPartnerKeyReceived {
                await onPartnerKeyReceived(publicKey, keyId)
            }
            quickPhraseSync?.refreshDeviceIdentity()
            return true
        } catch {
            logger.error("Failed to establish E2EE session: \(error)")
            return false
        }
    }

    @discardableResult
    private func send(_ message: WebSocketMessage) async -> Bool {
        await send(message, generation: connectionGeneration.current)
    }

    @discardableResult
    private func send(_ message: WebSocketMessage, generation: UInt64, trafficClass: RelayTrafficClass? = nil) async -> Bool {
        guard connectionGeneration.isCurrent(generation) else { return false }
        guard let task = webSocketTask else {
            logger.debug("No WebSocket task, cannot send message")
            return false
        }

        let data: Data
        do {
            data = try RelayPayloadLimits.encodeFrame(message)
        } catch {
            logger.error("Failed to encode WebSocket message: \(error)")
            return false
        }

        guard connectionGeneration.isCurrent(generation), webSocketTask === task else {
            return false
        }
        guard data.count <= RelayPayloadLimits.maxWebSocketFrameBytes else {
            logger.error("Refusing oversized WebSocket frame: \(data.count) bytes")
            return false
        }

        pendingSendBytes += data.count
        recordSendQueue()
        defer {
            if connectionGeneration.isCurrent(generation) {
                pendingSendBytes = max(0, pendingSendBytes - data.count)
                recordSendQueue()
            }
        }

        let sendStart = ContinuousClock.now
        do {
            try await task.send(.data(data))
            if let trafficClass {
                RelayTrafficMetrics.shared.recordWire(trafficClass, bytes: data.count)
            }
            TerminalTransportMetrics.shared.recordDuration(.webSocketSend, since: sendStart)
            return true
        } catch {
            TerminalTransportMetrics.shared.recordDuration(.webSocketSend, since: sendStart)
            logger.error("Failed to send WebSocket message: \(error)")
            await handleDisconnection(failedTask: task)
            return false
        }
    }

    private func sendEncrypted(_ message: WebSocketMessage) async {
        await enqueueEncrypted(message).value
    }

    private func enqueueEncrypted(_ message: WebSocketMessage, isValid: @escaping @MainActor () -> Bool = { true }, onSent: @escaping @Sendable (Bool) -> Void = { _ in }) -> Task<Void, Never> {
        if case .egressTunnel = message {
            guard canUseEgressTunnelTransport else {
                onSent(false)
                return Task { }
            }
        }

        let generation = connectionGeneration.current
        let sendId = UUID()
        let queuedAt = ContinuousClock.now
        pendingSendEnqueuedAt[sendId] = queuedAt
        recordSendQueue()

        if let terminalConnection {
            let previousAdmission = transportAdmission
            let admission = Task { @MainActor [weak self] () -> Task<Bool, Never> in
                _ = await previousAdmission?.value
                guard let self, self.connectionGeneration.isCurrent(generation), isValid() else { return Task { false } }
                return await terminalConnection.enqueueEncrypted(message)
            }
            transportAdmission = admission
            return Task { [weak self] in
                let sent = await (await admission.value).value
                onSent(sent)
                guard let self, self.connectionGeneration.isCurrent(generation) else { return }
                self.pendingSendEnqueuedAt.removeValue(forKey: sendId)
                self.recordSendQueue()
            }
        }

        if
            relaySupportsTransport, peerSupportsTransport, localTransportHelloSent, message.shouldEncrypt,
            message.messageType != "peerHello", let socket = webSocketTask {
            let previousAdmission = transportAdmission
            let transfer = Task { @MainActor [weak self] () -> Task<Bool, Never> in
                _ = await previousAdmission?.value
                guard let self, self.connectionGeneration.isCurrent(generation) else { return Task { false } }
                let transport = peerTransport
                await transport.setOnFailure { [weak self, weak socket] in
                    guard let self, let socket else { return }
                    await self.handleDisconnection(failedTask: socket)
                }
                guard self.connectionGeneration.isCurrent(generation), self.webSocketTask === socket else { return Task { false } }
                let legacyTail = pendingSend
                // Serial stream producers advance on socket writes, not one Relay
                // round trip per batch. ACKs still hold the four forwarding credits.
                let waitForForwarding = switch message {
                case .terminalStream,
                     .browserAudio:
                    false
                default:
                    true
                }
                return await transport.enqueue(message, isValid: { @MainActor [weak self, weak socket] in
                    guard let self, let socket, self.connectionGeneration.isCurrent(generation), self.webSocketTask === socket else { return false }
                    return isValid()
                }, waitForForwarding: waitForForwarding, encode: { [e2eeService] data in
                    try await e2eeService.encrypt(data)
                }, send: { @MainActor [weak self, weak socket] data in
                    // Drain pre-negotiation messages before the first v2 fragment,
                    // outside the encryption measurement.
                    await legacyTail?.value
                    guard let self, let socket, self.connectionGeneration.isCurrent(generation), self.webSocketTask === socket else { return false }
                    do { try await socket.send(.data(data))
                        return true
                    } catch { return false }
                })
            }
            transportAdmission = transfer
            return Task { [weak self] in
                let admitted = await transfer.value
                let sent = await admitted.value
                onSent(sent)
                guard let self, self.connectionGeneration.isCurrent(generation) else { return }
                self.pendingSendEnqueuedAt.removeValue(forKey: sendId)
                self.recordSendQueue()
            }
        }
        let previous = pendingSend
        let task = Task { [weak self] in
            _ = await previous?.value
            guard let self else { onSent(false)
                return
            }
            defer {
                if self.connectionGeneration.isCurrent(generation) {
                    self.pendingSendEnqueuedAt.removeValue(forKey: sendId)
                    self.recordSendQueue()
                }
            }
            guard !Task.isCancelled, self.connectionGeneration.isCurrent(generation), isValid() else {
                onSent(false)
                return
            }
            RelayTrafficMetrics.shared.recordWait(.sourceQueue, since: queuedAt)
            let sent = await self.performEncryptedSend(message, generation: generation)
            onSent(sent)
        }
        pendingSend = task
        return task
    }

    private func performEncryptedSend(_ message: WebSocketMessage, generation: UInt64) async -> Bool {
        guard connectionGeneration.isCurrent(generation), !Task.isCancelled else { return false }
        guard await e2eeService.isSessionEstablished else {
            logger.error("E2EE session not established, refusing to send sensitive message")
            return false
        }
        guard connectionGeneration.isCurrent(generation), !Task.isCancelled else { return false }

        do {
            let encryptedMessage = try await RelayPeerTransport.encryptLegacy(message, using: e2eeService)
            guard connectionGeneration.isCurrent(generation), !Task.isCancelled else { return false }
            return await send(encryptedMessage, generation: generation, trafficClass: message.trafficClass)
        } catch {
            logger.error("Failed to encrypt message: \(error)")
            return false
        }
    }

    private func recordSendQueue() {
        guard terminalConnection == nil else { return }
        TerminalTransportMetrics.shared.recordQueue(
            .webSocketSend,
            id: "host:\(id)",
            depth: pendingSendEnqueuedAt.count,
            bytes: pendingSendBytes
        )
    }

    private func pingLoop(using task: URLSessionWebSocketTask) async {
        while !Task.isCancelled, state.isConnected, webSocketTask === task {
            // Idle period between keep-alive pings.
            try? await Task.sleep(for: .seconds(pingIntervalSeconds))
            guard !Task.isCancelled, state.isConnected, webSocketTask === task else { break }

            awaitingPong = true
            await send(.ping)

            // Wait for the server's pong (or any other inbound frame) to clear the flag.
            try? await Task.sleep(for: .seconds(pongTimeoutSeconds))
            guard !Task.isCancelled, state.isConnected, webSocketTask === task else { break }

            if awaitingPong {
                logger.warning("No pong within \(pongTimeoutSeconds)s for \(viewerName) — connection is half-open, forcing reconnect")
                await handleDisconnection(failedTask: task)
                break
            }
        }
    }

    private func handleDisconnection(failedTask: URLSessionWebSocketTask) async {
        // A delayed failure from an old socket must never tear down its replacement.
        guard webSocketTask === failedTask else { return }

        await cleanupConnection()

        guard shouldReconnect else { return }

        reconnectionAttempt += 1
        // Exponential backoff: 1s, 2s, 4s, 8s, ... capped at maxBackoffDelay
        let exponent = min(reconnectionAttempt - 1, 20)
        let delay = min(maxBackoffDelay, Int(pow(2, Double(exponent))))
        await updateState(.reconnecting(attempt: reconnectionAttempt))
        logger.info("Reconnecting to \(viewerName) in \(delay)s (attempt \(reconnectionAttempt))")

        reconnectionDelayTask = Task { @MainActor [weak self] in
            guard let self else { return }

            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }

            guard !Task.isCancelled, self.shouldReconnect else { return }

            await self.performConnect()
        }
    }

    private func cleanupConnection() async {
        handshakeRecovery.cancel()
        if let connectionCleanup {
            await connectionCleanup.value
            return
        }
        let cleanup = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performConnectionCleanup()
            self.connectionCleanup = nil
        }
        connectionCleanup = cleanup
        await cleanup.value
    }

    private func performConnectionCleanup() async {
        let viewerWasConnected = isViewerConnected
        isViewerConnected = false
        messageInbox.reset()
        relaySupportsTransport = false
        relayTransportConfig = nil
        awaitingPong = false
        invalidateConnectionWork()
        connectedViewerDeviceName = nil
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        registrationRetryTask?.cancel()
        registrationRetryTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil

        if let terminalConnection {
            await terminalConnection.close()
            self.terminalConnection = nil
            await terminalConnections?.remove(viewerID: id, connection: terminalConnection)
        }
        await peerTransport.reset()
        if viewerWasConnected {
            await onViewerUnavailable?()
        }
    }

    private func markViewerUnavailableAndInvalidateWork() async {
        handshakeRecovery.cancel()
        let viewerWasConnected = isViewerConnected
        isViewerConnected = false
        connectedViewerDeviceName = nil
        invalidateConnectionWork()
        await peerTransport.reset()
        if viewerWasConnected {
            await onViewerUnavailable?()
        }
    }

    private func invalidateConnectionWork() {
        connectionGeneration.invalidate()
        peerConnection = nil
        statePush?.cancel()
        statePush = nil
        pendingStateSnapshot = nil
        pendingStateSnapshotStatusRevision = nil
        statePushRequested = false
        localTransportHelloSent = false
        peerSupportsTransport = false
        peerMaxTransportChunkBytes = nil
        peerSupportsBinaryAttachments = false
        peerSupportsEgressClient = false
        fallbackEgressChannel = nil
        fallbackEgressEpoch = UUID()
        terminalMessageEpoch = nil
        if let egressGateway, let oldEpoch = activeEgressGatewayEpoch {
            activeEgressGatewayEpoch = nil
            let viewerID = id
            Task { await egressGateway.resetViewer(viewerID: viewerID, expectedEpoch: oldEpoch) }
        }
        fileRequests.cancelAll()
        let oldUploads = fileUploads
        fileUploads = HostFileUploads()
        Task { await oldUploads.shutdown() }
        directoryRequests.cancelAll()
        browserRequests.cancelAll()
        quickPhraseSync?.reset()
        pendingInputCommand?.cancel()
        pendingInputCommand = nil
        pendingSend?.cancel()
        pendingSend = nil
        transportAdmission?.cancel()
        transportAdmission = nil
        pendingSendEnqueuedAt.removeAll(keepingCapacity: true)
        pendingSendBytes = 0
        recordSendQueue()
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let components = duration.components
        let milliseconds = components.seconds * 1_000
            + components.attoseconds / 1_000_000_000_000_000
        return max(0, Int(milliseconds))
    }

    private func applyNegotiatedTransportConfig() async {
        let negotiated = RelayTransportConfig.negotiate(
            relay: relaySupportsTransport ? relayTransportConfig : nil,
            peerMaxChunkBytes: peerSupportsTransport ? peerMaxTransportChunkBytes : nil
        )
        let binaryAttachments = relaySupportsTransport && peerSupportsTransport && peerSupportsBinaryAttachments
        await peerTransport.configure(negotiated, binaryAttachments: binaryAttachments)
        messageInbox.setMaximumBytes((negotiated.isExpanded ? 8 : 4) * RelayTransportFrame.maximumMessageBytes)
    }

    private func updateState(_ newState: ConnectionState) async {
        state = newState
        if let onConnectionStateChange {
            await onConnectionStateChange(newState)
        }
    }
}

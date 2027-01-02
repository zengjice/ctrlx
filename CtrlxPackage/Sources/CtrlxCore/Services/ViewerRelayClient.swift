import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation

/// Keeps JSONDecoder and its CPU work off MainActor while preserving the
/// receive loop's message order.
private actor WebSocketMessageDecoder {
    private let decoder: JSONDecoder

    package init() {
        self.decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    package func decode(_ data: Data) throws -> WebSocketMessage {
        try decoder.decode(WebSocketMessage.self, from: data)
    }
}

/// Errors that can occur during viewer relay communication.
public enum ViewerRelayClientError: Error, LocalizedError {
    case notConnected
    case timeout
    case transportFailed(String)
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to relay server"
        case .timeout:
            return "Request timed out"
        case let .transportFailed(message):
            return "Relay transport failed: \(message)"
        case let .commandFailed(message):
            return "Command failed: \(message)"
        }
    }
}

/// Client for connecting to a remote host via the external relay server as a "viewer" device.
///
/// This is the shared implementation used by both macOS and iOS
/// to connect to the relay server, register as a viewer, and exchange encrypted messages with a host.
@Observable
@MainActor
final public class ViewerRelayClient {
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
            case let .reconnecting(attempt): "Backoff (\(attempt))..."
            case let .error(message): "Error: \(message)"
            }
        }
    }

    // MARK: - Properties

    private let logger = Logger(label: "com.jicezeng.ctrlx.viewerrelayclient")
    private let messageDecoder = WebSocketMessageDecoder()
    @ObservationIgnored private var quickPhraseSync: QuickPhraseSyncSession?
    @ObservationIgnored package var testCommandHandler: (@MainActor @Sendable (CommandMessage) async -> CommandResponseMessage?)?

    package func configureQuickPhraseSync(store: QuickPhraseStore, pairID: String) {
        quickPhraseSync?.reset()
        quickPhraseSync = QuickPhraseSyncSession(store: store, pairID: pairID) { [weak self] message in
            await self?.sendEncrypted(.quickPhraseSync(message))
        }
    }

    package func simulateConnectedSessionStateForTesting(_ sessionState: SessionStateMessage) {
        setState(.connected)
        isHostConnected = true
        hasReceivedSessionState = true
        roomNotesRevision = sessionState.roomNotesRevision
        hostSupportsWorkspaceRooms = sessionState.supportsWorkspaceRooms == true
        hostWorkspaceRoomsRevision = sessionState.workspaceRoomsRevision
        diagnosticSessionState = sessionState
        diagnosticSessionStateAt = Date()
        workspaceInputState.update(sessionState)
        onSessionState?(sessionState)
    }

    package func deliverTerminalStreamForTesting(_ message: TerminalStreamMessage) {
        terminalStreamHandlers.deliver(message)
    }

    /// Current connection state
    public private(set) var state: ConnectionState = .disconnected

    /// Whether the host is currently connected to the relay
    public private(set) var isHostConnected = false

    public private(set) var hasReceivedSessionState = false
    /// Last received workspace for local read-only diagnostics. Connection flags
    /// determine freshness; retaining it does not establish that panes still exist.
    public private(set) var diagnosticSessionState: SessionStateMessage?
    public private(set) var diagnosticSessionStateAt: Date?

    public private(set) var hostSupportsTerminalPaste = false
    public private(set) var workspaceInputState = ViewerWorkspaceInputState()
    public private(set) var hostSupportsCodexQuestionAcknowledgement = false
    public private(set) var hostSupportsDirectoryCreation = false
    public private(set) var hostSupportsSessionWorktrees = false
    public private(set) var hostSupportsFileBrowsing = false
    public private(set) var hostSupportsPaneFiles = false
    public private(set) var resourceRooms: [ResourceRoom] = []
    public private(set) var roomNotesRevision: UUID?
    public private(set) var hostSupportsRoomNoteImages = false
    public private(set) var hostSupportsRoomNoteCompletion = false
    public private(set) var hostSupportsRoomNoteStatus = false
    public private(set) var hostSupportsRoomNoteDates = false
    public private(set) var hostSupportsRoomNotePinning = false
    public private(set) var hostSupportsRoomNoteSync = false
    public private(set) var hostSupportsRoomNoteCatalog = false
    package let roomNotesCache = RoomNotesMemoryCache()
    public var hostSupportsRoomNotes: Bool {
        roomNotesRevision != nil
    }

    public private(set) var hostSupportsArchivedAgents = false
    public private(set) var archivedAgentsRevision: UUID?
    public let archivedAgentsCache = ArchivedAgentsMemoryCache()
    public private(set) var hostSupportsWorkspaceRooms = false
    public private(set) var hostWorkspaceRoomsRevision: Int?
    public private(set) var hostRoomWorkflowVersion: Int?
    public private(set) var hostSupportsRemoteWorkflowModels = false
    public private(set) var hostSupportsWorkflowEnhancements = false
    public private(set) var hostSupportsPresetMaxRounds = false
    public private(set) var hostSupportsWorkflowAcceptance = false
    public var onRoomsChanged: (@MainActor @Sendable (Int) -> Void)?

    public private(set) var hostSupportsIndependentResources = false
    public private(set) var hostSupportsResourceAuthorization = false
    public private(set) var hostSupportsResourceRoomAttribution = false
    public private(set) var fileTabs: [HostFileTab] = []
    public private(set) var hostSupportsRepositoryFileLinks = false
    public private(set) var hostSupportsFileDownloads = false
    public private(set) var hostFileDownloadChunkBytes = FileBrowserLimits.chunkBytes
    public private(set) var negotiatedTransportConfig: RelayTransportConfig = .legacyDefault
    public private(set) var hostSupportsFileUploads = false
    public private(set) var hostSupportsMarkdownEditing = false
    public private(set) var hostConnectionEpoch = UUID()

    public var fileTransferEpoch: UUID {
        hostConnectionEpoch
    }

    public private(set) var hostSupportsTerminalFit = false
    public private(set) var hostSupportsPaneSplitSizing = false
    public private(set) var hostSupportsAgentForkInheritance = false
    public private(set) var hostSupportsAgentHandoff = false
    public private(set) var hostSupportsSameAgentContextFork = false
    public private(set) var hostSupportsAgentForkModelCustomization = false
    public private(set) var hostAgentForkModelCustomizationPluginIDs: Set<String> = []
    public private(set) var hostSupportsEgressGateway = false
    public private(set) var hostEgressAuthorized = false

    /// D07: Evaluates per-plugin Fork model customization support. Older Hosts
    /// advertising only `supportsAgentForkModelCustomization: true` without an
    /// explicit plugin list support Codex and Claude Code (never Antigravity).
    public func hostSupportsAgentForkModelCustomization(for pluginID: String) -> Bool {
        guard hostSupportsAgentForkModelCustomization else { return false }
        return hostAgentForkModelCustomizationPluginIDs.contains(pluginID)
    }

    public private(set) var hostSupportsWorkspaceClipboard = false
    public private(set) var hostSupportsBrowserAudio = false
    public private(set) var hostSupportsBrowserSharing = false
    public private(set) var hostSupportsBrowserBookmarks = false
    public private(set) var hostSupportsBrowserExtensions = false
    public private(set) var hostSupportsPaneBrowser = false
    public private(set) var hostSupportsBrowserStalePointerCleanup = false
    public private(set) var hostSupportsAgentImageInput = false
    public private(set) var browserTabs: [RemoteBrowserTab] = []
    @ObservationIgnored package let browserControlReleases = RemoteBrowserControlReleases()
    public private(set) var hostSupportsSimulatorViewing = false
    public private(set) var hostSupportsPaneSimulator = false
    public private(set) var hostSupportsPaneSimulatorCreation = false
    public private(set) var hostSupportsSimulatorClosing = false
    public private(set) var hostSupportsAgentHookTrust = false
    public private(set) var hostSupportsAgentModelControls = false
    public private(set) var hostSupportsSharedAgentModelShortcuts = false
    public private(set) var hostSupportsDashboard = false
    public private(set) var hostAgentWorkflowVersion: Int?
    public private(set) var hostAgentScheduleVersion: Int?
    public private(set) var hostSupportsAcknowledgeCompletedWorkflows = false
    public private(set) var hostSupportsWorkflowDirectoryGuard = false
    public private(set) var hostHomeDirectory: String?
    public private(set) var hostOrbieChatVersion: Int?
    public private(set) var hostAgentChatVersion: Int?
    public private(set) var hostWorkflowAgentPluginIDs: Set<String> = []
    public private(set) var simulatorTabs: [RemoteSimulatorTab] = []
    /// Whether the Host can check and install a macOS CtrlX app update.
    public private(set) var hostSupportsCtrlXAppUpdate = false
    /// Whether the Host accepts a Viewer-triggered refresh of its update feed.
    public private(set) var hostSupportsCtrlXAppUpdateCheck = false
    /// Latest Host-owned app update snapshot. Nil on old Hosts or while offline.
    public private(set) var ctrlXAppUpdateState: CtrlXAppUpdateState?

    package func rememberOpenedSimulator(_ tab: RemoteSimulatorTab) {
        if let index = simulatorTabs.firstIndex(where: { $0.id == tab.id }) {
            simulatorTabs[index] = tab
        } else {
            simulatorTabs.append(tab)
        }
    }

    package func rememberOpenedBrowser(_ tab: RemoteBrowserTab) {
        if let index = browserTabs.firstIndex(where: { $0.id == tab.id }) {
            browserTabs[index] = tab
        } else {
            browserTabs.append(tab)
        }
    }

    package func forgetClosedFileTab(_ id: UUID) {
        fileTabs.removeAll { $0.id == id }
    }

    package func rememberOpenedFileTab(_ tab: HostFileTab) {
        if let index = fileTabs.firstIndex(where: { $0.id == tab.id }) {
            fileTabs[index] = tab
        } else {
            fileTabs.append(tab)
        }
    }

    /// Name of the connected host device (if known)
    public private(set) var connectedHostName: String?

    /// Structured version-mismatch result, set when the host's peerHello fails
    /// compatibility and cleared on the next connection attempt. The human-readable
    /// text is still carried on the `.error` state; this property lets UI render
    /// update-required affordances without string parsing.
    public private(set) var versionMismatch: VersionCompatibility.VersionMismatch?

    /// True when the relay reported this host is blocked for lack of an
    /// active subscription. Cleared when the host connects again.
    public private(set) var hostSubscriptionInactive = false

    /// The WebSocket task
    private var webSocketTask: URLSessionWebSocketTask?

    /// The URL session for WebSocket connections
    private var urlSession: URLSession?

    /// Pair ID for the current connection
    private var pairId: String?

    /// Device ID for registration (this device as viewer)
    private var deviceId: String?

    /// Device name for registration (this device as viewer)
    private var deviceName: String?

    /// Public key for E2EE (Base64-encoded)
    private var publicKey: String?

    /// Public key ID for E2EE
    private var publicKeyId: String?

    /// Server URL for reconnection
    private var serverURL: URL?

    @ObservationIgnored private var pendingPushToken: String?
    @ObservationIgnored private var viewerRegistrationConfirmed = false

    /// Whether we should attempt reconnection
    private var shouldReconnect = false

    public private(set) var relayAccessRestriction: RelayAccessFailure?

    /// Current reconnection attempt
    private var reconnectionAttempt = 0

    /// Maximum backoff delay in seconds
    private let maxBackoffDelay = 60

    /// Seconds between keep-alive pings. Injectable so tests can exercise the
    /// half-open watchdog without waiting the production interval.
    private let pingIntervalSeconds: Int

    /// Seconds to wait for a pong (or any other inbound frame) after a keep-alive
    /// ping before treating the socket as half-open. Injectable (see above).
    private let pongTimeoutSeconds: Int

    /// Set right before a keep-alive ping is sent, cleared on ANY inbound frame.
    /// Two consecutive silent rounds are required before reconnecting. This
    /// catches genuinely half-open sockets after a network switch without making
    /// one delayed MainActor turn look like a dead connection.
    private var awaitingPong = false

    /// Task for receiving messages
    private var commandSendTasks: [UUID: Task<Void, Never>] = [:]
    private let readCache = RelayReadCache()
    private let sharedReads = RelayReadCoalescer()
    private var peerTransport = RelayPeerTransport()
    private let messageInbox = RelayMessageInbox()
    private var relaySupportsTransport = false
    private var peerSupportsTransport = false
    private var localTransportHelloSent = false
    private var relayTransportConfig: RelayTransportConfig?
    private var peerMaxTransportChunkBytes: Int?
    private var peerSupportsBinaryAttachments = false
    private var peerConnection: ViewerConnectedMessage?

    private var receiveTask: Task<Void, Never>?

    /// Task for ping/pong keep-alive
    private var pingTask: Task<Void, Never>?

    /// Short liveness watchdog armed on foreground resume / manual refresh so a
    /// half-open socket recovers immediately instead of waiting for two full
    /// keepalive rounds.
    private var foregroundProbeTask: Task<Void, Never>?
    private var foregroundProbeSendTask: Task<Void, Never>?
    private let foregroundProbeTimeout: Duration
    private var inboundFrameCount: UInt64 = 0

    /// Task for delayed reconnection (exponential backoff)
    private var reconnectionTask: Task<Void, Never>?

    /// Task for retrying registration (handles server-side race condition)
    private var registrationRetryTask: Task<Void, Never>?
    private let handshakeRecovery = RelayHandshakeRecovery()
    private let handshakeRetryInterval: Duration
    private var reconnectingManually = false
    private var disconnectRevision: UInt64 = 0
    private var connectionGeneration = ConnectionGeneration()
    private var activeSendCount = 0
    private var activeSendBytes = 0
    private var livenessPolicy = ConnectionLivenessPolicy()

    // MARK: - E2EE Properties

    /// E2EE service for encrypting/decrypting messages
    private var e2eeService: E2EEService?

    /// Partner's public key received during registration or connection (Base64-encoded)
    private var partnerPublicKey: String?

    /// Partner's public key ID
    private var partnerPublicKeyId: String?

    // MARK: - Pending Commands

    /// Type-erased response handlers keyed by command ID.
    private var pendingCommands: [UUID: @MainActor (Result<Any, Error>) -> Void] = [:]
    private let fileRequests = ViewerFileRequestQueue()
    private let directoryRequests = ViewerDirectoryRequestQueue()

    /// Timeout tasks keyed by command ID (for cancellation on response).
    /// These MUST be cancelled when responses arrive to prevent timeout handlers
    /// from firing after successful responses (race condition bug fix from iOS client).
    private var timeoutTasks: [UUID: Task<Void, Never>] = [:]

    // MARK: - Callbacks

    /// Called when a per-session state update arrives (carries the open form).
    public var onAgentSessionStatus: (@MainActor @Sendable (AgentSessionStatusMessage) -> Void)?

    /// Called when the host pushes the complete enabled-plugin presentation set.
    public var onPluginPresentations: (@Sendable (PluginPresentationsMessage) -> Void)?

    /// Called when the host pushes a pre-baked notification over the live socket
    /// (used for Mac Viewer desktop notifications).
    public var onAgentNotification: (@Sendable (AgentNotificationMessage) -> Void)?

    /// Called when session state is received from host
    public var onSessionState: (@MainActor @Sendable (SessionStateMessage) -> Void)?

    /// Per-pane terminal stream handlers, keyed by pane ID.
    /// Multiple panes can receive stream data concurrently.
    private var browserAudioHandlers: [UUID: @MainActor @Sendable (RemoteBrowserAudio) -> Void] = [:]

    package func registerBrowserAudio(_ streamID: UUID, handler: @escaping @MainActor @Sendable (RemoteBrowserAudio) -> Void) {
        browserAudioHandlers[streamID] = handler
    }

    package func unregisterBrowserAudio(_ streamID: UUID) {
        browserAudioHandlers[streamID] = nil
    }

    private var terminalStreamHandlers = TerminalStreamHandlerRegistry()
    private var legacyTerminalHandlerRegistrationIds: [String: UUID] = [:]

    /// Installs the current handler for a pane and returns its ownership token.
    /// Replacing a handler invalidates the old token; stale views therefore
    /// cannot unregister their successor's handler.
    @discardableResult
    public func registerTerminalStreamHandler(
        for paneId: String,
        handler: @MainActor @escaping @Sendable (TerminalStreamMessage) -> Void
    ) -> UUID {
        terminalStreamHandlers.register(paneId: paneId, handler: handler)
    }

    public func unregisterTerminalStreamHandler(
        for paneId: String,
        registrationId: UUID
    ) {
        terminalStreamHandlers.unregister(
            paneId: paneId,
            registrationId: registrationId
        )
    }

    /// Compatibility entry point for callers compiled against the original
    /// setter API. Its registration is token-owned as well, so a later `nil`
    /// cannot remove a replacement installed through the new API.
    @available(*, deprecated, message: "Use registerTerminalStreamHandler and token-based unregister")
    public func setTerminalStreamHandler(
        for paneId: String,
        handler: (@MainActor @Sendable (TerminalStreamMessage) -> Void)?
    ) {
        if let handler {
            legacyTerminalHandlerRegistrationIds[paneId] = registerTerminalStreamHandler(
                for: paneId,
                handler: handler
            )
        } else if let registrationId = legacyTerminalHandlerRegistrationIds.removeValue(forKey: paneId) {
            unregisterTerminalStreamHandler(for: paneId, registrationId: registrationId)
        }
    }

    /// Called when partner's public key is received (for persisting to settings)
    public var onPartnerKeyReceived: (@MainActor @Sendable (String, String) async -> Void)?

    /// Called when the host device disconnects (but pairing is still active)
    public var onHostDisconnected: (@MainActor @Sendable () async -> Void)?

    /// Called when this Viewer loses its Relay transport, without implying
    /// that the Host itself went offline.
    public var onTransportInterrupted: (@MainActor @Sendable () async -> Void)?

    /// Called when the server notifies that this pairing was removed by the other side
    public var onUnpaired: (@MainActor @Sendable () async -> Void)?

    // MARK: - Initialization

    /// - Parameters:
    ///   - pingIntervalSeconds: Seconds between keep-alive pings (default matches production).
    ///   - pongTimeoutSeconds: Seconds to await a pong before declaring the socket half-open.
    ///   - handshakeRetryInterval: Interval between handshake retries before replacing a stalled socket.
    ///   - foregroundProbeTimeout: Time to wait for any inbound frame after a foreground liveness probe.
    public init(
        pingIntervalSeconds: Int = 20,
        pongTimeoutSeconds: Int = 10,
        handshakeRetryInterval: Duration = .seconds(5),
        foregroundProbeTimeout: Duration = .seconds(3)
    ) {
        self.pingIntervalSeconds = pingIntervalSeconds
        self.pongTimeoutSeconds = pongTimeoutSeconds
        self.handshakeRetryInterval = handshakeRetryInterval
        self.foregroundProbeTimeout = foregroundProbeTimeout
    }

    private func setState(_ newState: ConnectionState) {
        state = newState
        logger.info("Connection state: \(newState)")
    }

    // MARK: - Connection Management

    /// Connect to a remote host via the relay server.
    ///
    /// - Parameters:
    ///   - serverURL: WebSocket URL of the relay server
    ///   - pairId: The pair ID from device pairing
    ///   - deviceId: Unique identifier for this device (as viewer)
    ///   - deviceName: Display name for this device
    ///   - publicKey: Base64-encoded public key for E2EE
    ///   - publicKeyId: Unique identifier for the public key
    ///   - e2eeService: E2EE service for encrypting/decrypting messages
    ///   - partnerPublicKey: Base64-encoded public key of the host (from pairing)
    ///   - partnerPublicKeyId: Unique identifier for the host's public key
    public func connect(
        serverURL: URL,
        pairId: String,
        deviceId: String,
        deviceName: String,
        publicKey: String,
        publicKeyId: String,
        e2eeService: E2EEService,
        partnerPublicKey: String? = nil,
        partnerPublicKeyId: String? = nil
    ) async {
        guard state != .connecting, !state.isConnected else {
            logger.warning("Already connected or connecting")
            return
        }

        if self.pairId != pairId {
            simulatorTabs = []
            fileTabs = []
            resourceRooms = []
            roomNotesRevision = nil
            hostSupportsRoomNoteImages = false
            hostSupportsRoomNoteCompletion = false
            hostSupportsRoomNoteStatus = false
            hostSupportsRoomNoteDates = false
            hostSupportsRoomNotePinning = false
            hostSupportsRoomNoteSync = false
            hostSupportsRoomNoteCatalog = false
            roomNotesCache.reset()
            hostSupportsArchivedAgents = false
            archivedAgentsRevision = nil
            archivedAgentsCache.reset()
            hostSupportsWorkspaceRooms = false
            hostWorkspaceRoomsRevision = nil
            hostRoomWorkflowVersion = nil
            hostSupportsRemoteWorkflowModels = false
            hostSupportsWorkflowEnhancements = false
            hostSupportsPresetMaxRounds = false
            hostSupportsWorkflowAcceptance = false
            hostSupportsIndependentResources = false
            hostSupportsResourceAuthorization = false
            hostSupportsResourceRoomAttribution = false
        }
        self.serverURL = serverURL
        self.pairId = pairId
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.publicKey = publicKey
        self.publicKeyId = publicKeyId
        self.e2eeService = e2eeService
        self.partnerPublicKey = partnerPublicKey
        self.partnerPublicKeyId = partnerPublicKeyId
        relayAccessRestriction = nil
        shouldReconnect = true
        reconnectionAttempt = 0
        versionMismatch = nil
        // Reset on a fresh connect (possibly to a different pair). NOT reset in
        // `cleanupConnection()` — that runs on every transient reconnect, and the
        // relay only re-emits `.hostSubscriptionInactive` on a blocked-host connect
        // or sweep, never on viewer re-register, so clearing it there would silently
        // drop the "Host's subscription expired" banner after any reconnect blip.
        hostSubscriptionInactive = false

        // Establish E2EE session if we have partner's public key from pairing
        if let partnerKey = partnerPublicKey, let partnerKeyId = partnerPublicKeyId {
            guard let keyData = Data(base64Encoded: partnerKey) else {
                let errorMessage = "Failed to decode partner public key - encryption setup failed"
                logger.error("\(errorMessage)")
                setState(.error(errorMessage))
                return
            }
            do {
                try await e2eeService.establishSession(
                    partnerPublicKey: keyData,
                    partnerKeyId: partnerKeyId,
                    pairId: pairId
                )
                logger.info("E2EE session established with partner from pairing info")
            } catch {
                let errorMessage = "Failed to establish E2EE session: \(error.localizedDescription)"
                logger.error("\(errorMessage)")
                setState(.error(errorMessage))
                return
            }
        }

        await performConnect()
    }

    /// Disconnect from the relay server
    public func disconnect() async {
        disconnectRevision &+= 1
        relayAccessRestriction = nil
        shouldReconnect = false
        await cleanupConnection()
        setState(.disconnected)
    }

    /// Replace only this Host's socket, retaining its pairing.
    public func reconnect() async {
        guard !reconnectingManually else { return }
        reconnectingManually = true
        defer { reconnectingManually = false }
        let revision = disconnectRevision &+ 1
        await disconnect()
        guard disconnectRevision == revision else { return }
        await enableReconnectAndRetry()
    }

    /// Reset reconnection backoff and immediately attempt to reconnect.
    public func reconnectImmediately() async {
        if relayAccessRestriction != nil {
            await retryRelayAccessIfAvailable()
            return
        }
        guard shouldReconnect else {
            logger.debug("Not configured to reconnect, ignoring reconnectImmediately()")
            return
        }

        if state.isConnected {
            guard !viewerRegistrationConfirmed || !isHostConnected else {
                logger.debug("Relay and Host are already connected; probing liveness")
                await probeConnectionLiveness()
                return
            }

            logger.info("Relay is connected but Host presence is stale; refreshing registration")
            await sendViewerRegistration()
            return
        }

        guard state != .connecting else {
            logger.debug("Already connected or connecting, ignoring reconnectImmediately()")
            return
        }

        logger.info("Immediate reconnection requested, cancelling pending backoff and resetting")

        reconnectionTask?.cancel()
        reconnectionTask = nil

        reconnectionAttempt = 0
        await performConnect()
    }

    /// Sends a lightweight keep-alive ping on an apparently healthy connection
    /// and replaces the socket immediately if no inbound frame arrives within
    /// `foregroundProbeTimeout`. Arms the timeout BEFORE attempting the socket
    /// write so a full/stalled send buffer on a half-open socket cannot prevent
    /// the watchdog from firing or stall sibling host refreshes.
    public func probeConnectionLiveness() async {
        guard
            shouldReconnect, state.isConnected, viewerRegistrationConfirmed, isHostConnected,
            foregroundProbeTask == nil, let task = webSocketTask else { return }
        let generation = connectionGeneration.current
        let baseline = inboundFrameCount
        let timeout = foregroundProbeTimeout

        foregroundProbeTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard
                let self, !Task.isCancelled,
                self.connectionGeneration.isCurrent(generation),
                self.webSocketTask === task,
                self.state.isConnected,
                self.inboundFrameCount == baseline else { return }
            self.foregroundProbeTask = nil
            self.foregroundProbeSendTask?.cancel()
            self.foregroundProbeSendTask = nil
            self.logger.warning("No inbound frame after foreground liveness probe — reconnecting immediately")
            await self.handleDisconnection(failedTask: task, generation: generation, reconnectImmediately: true)
        }

        foregroundProbeSendTask?.cancel()
        foregroundProbeSendTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.send(.ping, using: task, generation: generation)
            if self.connectionGeneration.isCurrent(generation), self.webSocketTask === task {
                self.foregroundProbeSendTask = nil
            }
        }
    }

    /// Re-enable reconnection after a terminal failure (e.g. version mismatch) and
    /// immediately attempt to reconnect.
    ///
    /// `handleVersionMismatch` sets `shouldReconnect = false` so the client stops
    /// retrying a broken handshake. E2E scenarios that "upgrade" the peer and then
    /// expect the connection to recover call this to flip the flag back on and
    /// trigger a fresh `performConnect`.
    public func enableReconnectAndRetry() async {
        relayAccessRestriction = nil
        shouldReconnect = true
        reconnectionTask?.cancel()
        reconnectionTask = nil
        reconnectionAttempt = 0
        versionMismatch = nil

        guard !state.isConnected, state != .connecting else {
            logger.debug("Already connected or connecting, ignoring enableReconnectAndRetry()")
            return
        }

        await performConnect()
    }

    private func scheduleRelayAccessRecovery(_ failure: RelayAccessFailure) {
        guard RelayAccessRecovery.canPoll(failure) else { return }
        reconnectionTask?.cancel()
        reconnectionTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
                guard let self, self.relayAccessRestriction == failure else { return }
                await self.retryRelayAccessIfAvailable()
            }
        }
    }

    private func retryRelayAccessIfAvailable() async {
        guard let failure = relayAccessRestriction, RelayAccessRecovery.canPoll(failure), let serverURL, let pairId else { return }
        let generation = connectionGeneration.current
        do {
            @Dependency(RelayAccessClient.self) var access
            let status = try await access.status(serverURL.absoluteString, pairId, "viewer")
            guard
                connectionGeneration.isCurrent(generation), relayAccessRestriction == failure,
                RelayAccessRecovery.canResume(failure, status: status) else { return }
            reconnectionTask?.cancel()
            reconnectionTask = nil
            await enableReconnectAndRetry()
        } catch {
            logger.debug("Relay quota recovery check failed: \(error)")
        }
    }

    // MARK: - Sending Messages

    /// Send a command and wait for response with type-safe return type.
    ///
    /// - Parameters:
    ///   - command: The command specification to send (conforms to `CommandSpec`)
    ///   - paneId: The tmux pane ID to target
    ///   - timeout: Maximum time to wait for response (default: 15 seconds)
    /// - Returns: Result containing the command's associated Response type or Error
    public func sendCommand<C: CommandSpec>(
        _ command: C,
        paneId: String,
        timeout: TimeInterval = 15,
        inputBinding: ViewerWorkspaceInputBinding? = nil,
        expectedHostConnectionEpoch: UUID? = nil
    ) async -> Result<C.Response, Error> {
        let epoch = hostConnectionEpoch
        let deadline = ContinuousClock.now + .seconds(timeout)
        var attemptTimeout = timeout
        var retryDelay: Duration = .milliseconds(100)
        while true {
            let result = await sendCommand(
                command,
                paneId: paneId,
                timeout: attemptTimeout,
                inputBinding: inputBinding,
                expectedHostConnectionEpoch: expectedHostConnectionEpoch,
                coalesce: true
            )
            guard
                command.commandType.usesFileRequestQueue || command.commandType.usesDirectoryRequestQueue,
                case let .failure(error as ViewerRelayClientError) = result,
                case let .commandFailed(message) = error,
                message == FileBrowserLimits.busyError else { return result }
            // Only this explicit rejection proves the Host never started the operation.
            // A timed-out older request may still occupy a Host slot.
            guard hostConnectionEpoch == epoch else { return .failure(ViewerRelayClientError.notConnected) }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return .failure(ViewerRelayClientError.timeout) }
            do { try await Task.sleep(for: min(retryDelay, remaining)) }
            catch { return .failure(CancellationError()) }
            guard hostConnectionEpoch == epoch else { return .failure(ViewerRelayClientError.notConnected) }
            let components = ContinuousClock.now.duration(to: deadline).components
            attemptTimeout = Double(components.seconds) + Double(components.attoseconds) / 1E18
            guard attemptTimeout > 0 else { return .failure(ViewerRelayClientError.timeout) }
            retryDelay = min(retryDelay * 2, .seconds(1))
        }
    }

    private func sendCommand<C: CommandSpec>(
        _ command: C, paneId: String, timeout: TimeInterval, inputBinding: ViewerWorkspaceInputBinding?,
        expectedHostConnectionEpoch: UUID?, coalesce: Bool
    ) async -> Result<C.Response, Error> {
        let expectedEpoch: UUID?
        if case let .markHandled(spec) = command.commandType, spec.isConditional || spec.requiresCompletionIDCapability {
            expectedEpoch = expectedHostConnectionEpoch ?? hostConnectionEpoch
        } else if case let .manageAgentWorkflows(spec) = command.commandType, spec.operation.requiresAcknowledgeCompletedCapability {
            expectedEpoch = expectedHostConnectionEpoch ?? hostConnectionEpoch
        } else {
            expectedEpoch = expectedHostConnectionEpoch
        }
        guard state.isConnected, matchesHostConnection(expectedEpoch) else {
            return .failure(ViewerRelayClientError.notConnected)
        }

        switch command.commandType {
        case let .moveAgentTab(spec):
            guard workspaceInputState.canMoveAgentTab(spec, paneID: paneId) else {
                return .failure(ViewerRelayClientError.commandFailed("The Agent or folder changed. Refresh the tabs and try again."))
            }
        case let .markHandled(spec) where spec.isConditional && !workspaceInputState.supportsConditionalMarkHandled:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to synchronize read replies."))
        case let .markHandled(spec) where spec.requiresCompletionIDCapability && !hostSupportsAcknowledgeCompletedWorkflows:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to synchronize completed attention."))
        case let .createTmuxWindow(spec) where spec.resourceSessionID != nil && !hostSupportsIndependentResources:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to add a terminal to this session."))
        case let .setSessionPinned(spec) where spec.resourceSessionID != nil && !hostSupportsIndependentResources:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to pin this folder."))
        case .manageRoomNotes where !hostSupportsRoomNotes:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host to use shared notes."))
        case .manageArchivedAgents where !hostSupportsArchivedAgents:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use Archived Agent Tabs."))
        case .manageWorkspaceRooms where !hostSupportsWorkspaceRooms:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to manage unified Rooms."))
        case let .killTmuxWindow(spec) where (spec.skipArchive == true || spec.archiveNote != nil) && !hostSupportsArchivedAgents:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use archive options when closing tabs."))
        case let .killTmuxSession(spec) where (spec.skipArchive == true || spec.archiveNote != nil) && !hostSupportsArchivedAgents:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use archive options when closing folders."))
        case let .resourceTab(spec) where spec.skipArchive == true && !hostSupportsArchivedAgents:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use archive options when closing folders."))
        case let .closeTerminalTab(spec) where (spec.skipArchive == true || spec.archiveNote != nil) && !hostSupportsArchivedAgents:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use archive options when closing tabs."))
        case let .manageRoomNotes(request):
            if request.pinExternalWorkspaceSource == true {
                guard hostSupportsWorkspaceRooms else {
                    return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to protect Notes when promoting a Room."))
                }
            }
            switch request.operation {
            case .pinPromotionSource,
                 .unpinPromotionSource:
                guard hostSupportsWorkspaceRooms else {
                    return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to protect Notes when promoting a Room."))
                }
            case .catalog,
                 .content,
                 .thumbnail:
                guard hostSupportsRoomNoteCatalog else { return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to load notes on demand.")) }
            case .synchronize,
                 .readChanges,
                 .savePatch:
                guard hostSupportsRoomNoteSync else { return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use incremental notes.")) }
            case .saveContent,
                 .writeChunk:
                guard hostSupportsRoomNoteImages else { return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use images in notes.")) }
            case .setCompleted:
                guard hostSupportsRoomNoteCompletion else { return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to complete notes.")) }
            case .setStatus:
                guard hostSupportsRoomNoteStatus else { return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use pending acceptance for notes.")) }
            case .setReminderDate:
                guard hostSupportsRoomNoteDates else { return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to set note reminder dates.")) }
            case .setPinned:
                guard hostSupportsRoomNotePinning else { return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to pin notes.")) }
            case let .importLegacy(notes):
                if notes.contains(where: { $0.reminderDate != nil }) {
                    guard hostSupportsRoomNoteDates else { return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to import notes with reminder dates.")) }
                }
                if notes.contains(where: { $0.pinnedAt != nil }) {
                    guard hostSupportsRoomNotePinning else { return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to import pinned notes.")) }
                }
            default: break
            }
        case .resourceTab where !hostSupportsIndependentResources:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use independent resource tabs."))
        case let .resourceTab(spec) where spec.sourceRoomID != nil && !hostSupportsResourceRoomAttribution:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to open resources attributed to a unified Room."))
        case let .forkAgentSession(spec) where spec.inheritsSourceConfiguration == true && !hostSupportsAgentForkInheritance:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to Fork with the source configuration."))
        case let .forkAgentSession(spec) where spec.useContextFork == true && !hostSupportsSameAgentContextFork:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use Context Fork for the same Agent type."))
        case let .forkAgentSession(spec) where spec.usesForkModelCustomization && !hostSupportsAgentForkModelCustomization(for: spec.source.pluginID):
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to customize Model and Reasoning Effort when Forking."))
        case let .forkAgentSession(spec) where spec.isCrossAgentHandoff && !hostSupportsAgentHandoff:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to hand off conversations across Agents."))
        case .retryAgentHandoffDelivery where !hostSupportsAgentHandoff:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to retry Agent handoff delivery."))
        case .manageAgentChat where hostAgentChatVersion != AgentChatWire.version:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use Agent chat."))
        case .manageOrbieChat where hostOrbieChatVersion != OrbieChatWire.version:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to chat with Orbie."))
        case .manageAgentWorkflows where hostAgentWorkflowVersion != AgentWorkflowWire.version:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to manage Agent workflows."))
        case .manageAgentSchedules where hostAgentScheduleVersion != AgentScheduleWire.version:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to manage Agent schedules."))
        case let .manageAgentWorkflows(spec) where spec.operation.requiresAcknowledgeCompletedCapability && !hostSupportsAcknowledgeCompletedWorkflows:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to mark all completed workflows read."))
        case let .manageAgentWorkflows(spec) where spec.operation.requiresRoomWorkflowCapability && hostRoomWorkflowVersion != AgentWorkflowWire.roomWorkflowVersion:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use cross-Host Room workflows."))
        case let .manageAgentWorkflows(spec) where spec.operation.requiresRemoteWorkflowModelsCapability && !hostSupportsRemoteWorkflowModels:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to load remote models and effort options."))
        case let .manageAgentWorkflows(spec) where spec.operation.requiresEnhancementsCapability && !hostSupportsWorkflowEnhancements:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use workflow auto-create Fork, auto-recycle, built-in preset options, or start-time Room selection."))
        case let .manageAgentWorkflows(spec) where spec.operation.requiresPresetMaxRoundsCapability && !hostSupportsPresetMaxRounds:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to customize max rounds for built-in workflows."))
        case let .manageAgentWorkflows(spec) where spec.operation.requiresAcceptanceCapability && !hostSupportsWorkflowAcceptance:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use workflow acceptance testing (Design/Verify test cases and return-to-loop)."))
        case .trustAgentHooks where !hostSupportsAgentHookTrust:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to approve hooks from CtrlX."))
        case .setAgentModelShortcuts where !hostSupportsSharedAgentModelShortcuts:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to share model shortcut preferences."))
        case .agentModelControls where !hostSupportsAgentModelControls:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use model shortcuts."))
        case .readDashboard where !hostSupportsDashboard:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to view its Dashboard"))
        case .checkCtrlXAppUpdate where !hostSupportsCtrlXAppUpdateCheck:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to check for CtrlX updates remotely"))
        case .installCtrlXAppUpdate where !hostSupportsCtrlXAppUpdate:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to install CtrlX updates remotely"))
        case let .sendKeystroke(spec) where spec.acknowledgeCompletion == true && !workspaceInputState.supportsIdentity:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to confirm draft submission"))
        case let .sendDroppedFiles(spec) where spec.expectedAgent != nil && !hostSupportsAgentImageInput:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to add annotated screenshots to an Agent"))
        case .controlSimulator where !hostSupportsWorkspaceClipboard:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host to use simulator clipboard controls."))
        case .browseSimulator where !hostSupportsSimulatorViewing:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to view iOS simulators"))
        case .closeSimulator where !hostSupportsSimulatorClosing:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to close simulator tabs"))
        case let .openPaneSimulator(spec):
            if !hostSupportsPaneSimulator {
                return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to open a pane's iOS simulator"))
            }
            if spec.createsNew, !hostSupportsPaneSimulatorCreation {
                return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to create another iOS simulator"))
            }
        case .browseBrowser where !hostSupportsBrowserSharing:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to share Chromium browsers"))
        case let .browseBrowser(spec):
            if case .bookmarks = spec.operation, !hostSupportsBrowserBookmarks {
                return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to use browser bookmarks"))
            }
            if case .audio = spec.operation, !hostSupportsBrowserAudio {
                return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to receive page sound"))
            }
            if spec.operation == .copy || spec.operation.isClipboardPaste, !hostSupportsWorkspaceClipboard {
                return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to copy and paste in workspace tabs"))
            }
            if case .extensions = spec.operation, !hostSupportsBrowserExtensions {
                return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to manage browser extensions"))
            }
            if case .openPane = spec.operation, !hostSupportsPaneBrowser {
                return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to open a pane's browser"))
            }
        case .browseFiles where !hostSupportsFileBrowsing:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to browse files"))
        case let .browseFiles(spec):
            if case .tabs = spec.operation, !hostSupportsPaneFiles {
                return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to share Files tabs"))
            }
            if case .repositoryInfo = spec.operation, !hostSupportsRepositoryFileLinks {
                return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to open repository file links"))
            }
            if case .download = spec.operation, !hostSupportsFileDownloads {
                return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to download files"))
            }
            if case .upload = spec.operation, !hostSupportsFileUploads {
                return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to upload files"))
            }
            if case .saveMarkdown = spec.operation, !hostSupportsMarkdownEditing {
                return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to edit Markdown files"))
            }
        case .createSessionDirectory where !hostSupportsDirectoryCreation:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to create folders"))
        case .prepareSessionWorktree where !hostSupportsSessionWorktrees:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to start rooms in new worktrees"))
        case let .createTmuxSession(spec) where spec.worktree != nil && !hostSupportsSessionWorktrees:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to start rooms in new worktrees"))
        case .expandCodexQuestions where !hostSupportsCodexQuestionAcknowledgement:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to automatically expand Codex questions"))
        case .pasteTerminalText where !hostSupportsTerminalPaste:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to paste clipboard text"))
        case let .resizeTmuxPane(spec) where spec.userInitiated == true && !hostSupportsTerminalFit:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to fit terminal panes"))
        case let .splitTmuxPane(spec) where spec.sizeFraction != nil && !hostSupportsPaneSplitSizing:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to set terminal split proportions"))
        case .closeTerminalTab where !workspaceInputState.supportsGuardedTerminalTabClose:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to close terminal tabs from this device."))
        case .syncAgentSessionTitle where !workspaceInputState.supportsGuardedAgentControl:
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to sync Agent session titles from this device."))
        default:
            break
        }

        let targetBinding: ViewerWorkspaceInputBinding?
        switch command.commandType {
        case .startTerminalStream,
             .sendKeystroke,
             .sendRawInput,
             .sendDroppedFiles,
             .pasteTerminalText,
             .expandCodexQuestions,
             .submitEditorContent,
             .cancelEditorSession,
             .setYoloMode,
             .markHandled,
             .splitTmuxPane,
             .selectTmuxPane,
             .captureTmuxPane,
             .cancelOperation:
            targetBinding = workspaceInputState.binding(paneID: paneId)
        case .resizeTmuxPane,
             .selectTmuxWindow:
            targetBinding = workspaceInputState.windowBinding(target: paneId)
        case let .selectTmuxSession(spec):
            targetBinding = workspaceInputState.sessionBinding(name: spec.sessionName)
        case let .killTmuxWindow(spec):
            targetBinding = workspaceInputState.windowBinding(target: spec.windowId)
        case let .setWindowName(spec):
            targetBinding = workspaceInputState.windowBinding(target: spec.windowId)
        case let .syncAgentSessionTitle(spec):
            targetBinding = workspaceInputState.windowBinding(target: spec.windowId)
        case let .killTmuxSession(spec):
            targetBinding = workspaceInputState.sessionBinding(name: spec.sessionName)
        case let .closeTerminalTab(spec):
            if spec.scope == .pane {
                targetBinding = workspaceInputState.binding(paneID: spec.paneID ?? paneId)
            } else {
                targetBinding = workspaceInputState.windowBinding(target: spec.windowID)
            }
        case let .renameTmuxSession(spec):
            targetBinding = workspaceInputState.sessionBinding(name: spec.sessionName)
        case let .setSessionDescription(spec):
            targetBinding = workspaceInputState.sessionBinding(name: spec.sessionName)
        case let .setSessionColor(spec):
            targetBinding = workspaceInputState.sessionBinding(name: spec.sessionName)
        case let .setSessionEmoji(spec):
            targetBinding = workspaceInputState.sessionBinding(name: spec.sessionName)
        case let .setSessionPinned(spec):
            if let resourceSessionID = spec.resourceSessionID {
                guard resourceRooms.contains(where: { $0.id == resourceSessionID && $0.name == spec.sessionName }) else {
                    return .failure(ViewerRelayClientError.commandFailed("The folder changed. Refresh the folder list and try again."))
                }
                targetBinding = nil
            } else {
                targetBinding = workspaceInputState.sessionBinding(name: spec.sessionName)
            }
        case let .setSessionState(spec):
            targetBinding = workspaceInputState.sessionBinding(name: spec.sessionName)
        case let .prepareAgentFork(spec):
            targetBinding = workspaceInputState.binding(paneID: spec.source.paneID)
        case let .openPaneSimulator(spec):
            targetBinding = workspaceInputState.binding(paneID: spec.sourcePaneID)
        case let .moveAgentTab(spec):
            targetBinding = workspaceInputState.binding(paneID: spec.paneID)
        case let .forkAgentSession(spec):
            targetBinding = workspaceInputState.binding(paneID: spec.source.paneID)
        case let .retryAgentHandoffDelivery(spec):
            targetBinding = workspaceInputState.binding(paneID: spec.paneID)
        case let .restartAgentSession(spec):
            targetBinding = workspaceInputState.binding(paneID: spec.source.paneID)
        case let .recoverWorkspacePane(spec):
            targetBinding = workspaceInputState.binding(paneID: spec.paneID)
        case let .createTmuxWindow(spec):
            targetBinding = spec.resourceSessionID == nil ? workspaceInputState.sessionBinding(name: spec.sessionName) : nil
        case let .moveTmuxWindows(spec):
            targetBinding = workspaceInputState.sessionBinding(name: spec.sessionName)
        case let .setSharedTerminalLayout(spec):
            targetBinding = workspaceInputState.sessionBinding(name: spec.sessionName)
        case let .checkRunningProcesses(spec):
            switch spec.target {
            case let .window(id): targetBinding = workspaceInputState.windowBinding(target: id)
            case let .session(name): targetBinding = workspaceInputState.sessionBinding(name: name)
            }
        case let .browseFiles(spec):
            targetBinding = spec.operation.usesSourcePane && !paneId.isEmpty ? workspaceInputState.binding(paneID: paneId) : nil
        default:
            targetBinding = nil
        }
        let expectedWorkspacePane: WorkspacePaneIdentity?
        if let current = targetBinding {
            do {
                expectedWorkspacePane = try (inputBinding ?? current).expectedPane(current: current)
            } catch { return .failure(error) }
        } else {
            expectedWorkspacePane = nil
        }
        if case .setWindowName = command.commandType, !workspaceInputState.supportsGuardedAgentControl {
            return .failure(ViewerRelayClientError.commandFailed("Update the Host Mac to rename tabs from this device."))
        }
        let readKey = CommandMessage(paneId: paneId, command: command.commandType, expectedWorkspacePane: expectedWorkspacePane).conditionalReadKey
        if coalesce, peerConnection?.connectionID != nil, let readKey, C.Response.self == CommandResponseMessage.self {
            let result = await sharedReads.read(key: "\(hostConnectionEpoch):\(timeout):\(readKey)") { [self] in
                let result = await sendCommand(
                    command,
                    paneId: paneId,
                    timeout: timeout,
                    inputBinding: inputBinding,
                    expectedHostConnectionEpoch: expectedEpoch,
                    coalesce: false
                )
                return result.flatMap { response in
                    guard let response = response as? CommandResponseMessage else { return .failure(RelayTransportError.invalidFrame) }
                    return .success(response)
                }
            }
            return result.flatMap { response in
                guard let response = response as? C.Response else { return .failure(RelayTransportError.invalidFrame) }
                return .success(response)
            }
        }
        let cachedRead = readCache.get(readKey)
        let readEpoch = hostConnectionEpoch
        let commandMessage = CommandMessage(
            paneId: paneId,
            command: command.commandType,
            expectedWorkspacePane: expectedWorkspacePane,
            knownResponseID: cachedRead?.contentID,
            readLifetimeMilliseconds: Int(max(0, min(600, timeout)) * 1_000)
        )
        let commandStarted = ContinuousClock.now

        if let testCommandHandler {
            guard let response = await testCommandHandler(commandMessage) else {
                return .failure(ViewerRelayClientError.notConnected)
            }
            guard response.success else {
                return .failure(ViewerRelayClientError.commandFailed(response.error ?? "Command failed"))
            }
            if let typedResponse = response as? C.Response {
                return .success(typedResponse)
            }
            return .failure(ViewerRelayClientError.transportFailed("Unexpected response type"))
        }

        // Fire-and-forget: just write to the WebSocket and return a synthetic success.
        // The command type declares it doesn't need a response, so no handler or timeout.
        guard command.commandType.requiresResponse else {
            guard await sendEncrypted(.command(commandMessage), expectedHostConnectionEpoch: expectedEpoch) else {
                return .failure(
                    ViewerRelayClientError.transportFailed("Unable to send relay message")
                )
            }
            // All fire-and-forget commands currently use CommandResponseMessage as Response
            if let response = CommandResponseMessage.success(for: commandMessage.id) as? C.Response {
                return .success(response)
            }
            return .failure(ViewerRelayClientError.transportFailed("Unexpected response type"))
        }

        let generation = connectionGeneration.current
        guard let task = webSocketTask else {
            return .failure(ViewerRelayClientError.notConnected)
        }
        let legacyRenameBinding: ViewerWorkspaceInputBinding? = if
            case .setWindowName = commandMessage.command, case .legacyWindow = targetBinding {
            targetBinding
        } else {
            nil
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<C.Response, Error>, Never>) in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .failure(CancellationError()))
                    return
                }
                pendingCommands[commandMessage.id] = { [weak self] result in
                    RelayTrafficMetrics.shared.recordWait(.commandRoundTrip, since: commandStarted)
                    switch result {
                    case let .success(anyResponse):
                        let restored: Any
                        do {
                            if let response = anyResponse as? CommandResponseMessage {
                                let full = try response.restoringRead(from: cachedRead, requestedID: commandMessage.knownResponseID)
                                if self?.hostConnectionEpoch == readEpoch {
                                    self?.readCache.store(full, for: readKey)
                                }
                                restored = full
                            } else {
                                restored = anyResponse
                            }
                        } catch {
                            continuation.resume(returning: .failure(error))
                            return
                        }
                        if let typedResponse = restored as? C.Response {
                            continuation.resume(returning: .success(typedResponse))
                        } else {
                            continuation.resume(returning: .failure(ViewerRelayClientError.transportFailed("Unexpected response type")))
                        }
                    case let .failure(error):
                        continuation.resume(returning: .failure(error))
                    }
                }

                self.commandSendTasks[commandMessage.id] = Task {
                    defer { self.commandSendTasks.removeValue(forKey: commandMessage.id) }
                    if case let .listSessionDirectories(spec) = commandMessage.command {
                        do {
                            try await self.directoryRequests.acquire(commandMessage.id, spec: spec)
                        } catch {
                            self.directoryRequests.release(commandMessage.id)
                            self.timeoutTasks.removeValue(forKey: commandMessage.id)?.cancel()
                            self.pendingCommands.removeValue(forKey: commandMessage.id)?(.failure(error))
                            return
                        }
                    } else if commandMessage.command.usesFileRequestQueue {
                        do { try await self.fileRequests.acquire(commandMessage.id, command: commandMessage.command) }
                        catch {
                            self.fileRequests.release(commandMessage.id)
                            self.timeoutTasks.removeValue(forKey: commandMessage.id)?.cancel()
                            self.pendingCommands.removeValue(forKey: commandMessage.id)?(.failure(error))
                            return
                        }
                    }
                    guard
                        !Task.isCancelled, self.pendingCommands[commandMessage.id] != nil,
                        self.hostConnectionEpoch == readEpoch else {
                        self.fileRequests.release(commandMessage.id)
                        self.directoryRequests.release(commandMessage.id)
                        self.timeoutTasks.removeValue(forKey: commandMessage.id)?.cancel()
                        self.pendingCommands.removeValue(forKey: commandMessage.id)?(.failure(ViewerRelayClientError.notConnected))
                        return
                    }
                    guard
                        await self.sendEncrypted(
                            .command(commandMessage),
                            using: task,
                            generation: generation,
                            expectedHostConnectionEpoch: expectedEpoch,
                            legacyRenameBinding: legacyRenameBinding
                        ) else {
                        self.fileRequests.release(commandMessage.id)
                        self.directoryRequests.release(commandMessage.id)
                        self.timeoutTasks.removeValue(forKey: commandMessage.id)?.cancel()
                        if let handler = self.pendingCommands.removeValue(forKey: commandMessage.id) {
                            handler(.failure(ViewerRelayClientError.transportFailed("Unable to send relay message")))
                        }
                        return
                    }
                }

                let commandId = commandMessage.id
                timeoutTasks[commandId] = Task {
                    try? await Task.sleep(for: .seconds(timeout))
                    guard !Task.isCancelled else { return }
                    self.timeoutTasks.removeValue(forKey: commandId)
                    self.commandSendTasks.removeValue(forKey: commandId)?.cancel()
                    self.fileRequests.release(commandId)
                    self.directoryRequests.release(commandId)
                    if let handler = self.pendingCommands.removeValue(forKey: commandId) {
                        handler(.failure(ViewerRelayClientError.timeout))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                if !self.fileRequests.hasSlot(commandMessage.id), !self.directoryRequests.hasSlot(commandMessage.id) {
                    self.timeoutTasks.removeValue(forKey: commandMessage.id)?.cancel()
                }
                self.commandSendTasks.removeValue(forKey: commandMessage.id)?.cancel()
                self.pendingCommands.removeValue(forKey: commandMessage.id)?(.failure(CancellationError()))
            }
        }
    }

    /// Send a `CommandType` to the host, discarding the typed response.
    ///
    /// This is a convenience wrapper around `sendCommand(_:paneId:)` that dispatches
    /// the enum variant to the underlying generic method. Useful when the caller doesn't
    /// need the response (fire-and-forget style).
    @discardableResult
    public func send(_ command: CommandType, paneId: String, inputBinding: ViewerWorkspaceInputBinding? = nil) async -> Bool {
        switch command {
        case let .manageRoomNotes(spec):
            return (try? await sendCommand(spec, paneId: "").get())?.success == true
        case let .manageArchivedAgents(spec):
            return (try? await sendCommand(spec, paneId: "").get())?.success == true
        case let .resourceTab(spec):
            guard hostSupportsIndependentResources, spec.sourceRoomID == nil || hostSupportsResourceRoomAttribution else { return false }
            return (try? await sendCommand(spec, paneId: "").get())?.success == true
        case let .manageAgentChat(spec):
            return (try? await sendCommand(spec, paneId: paneId).get())?.success == true
        case let .manageOrbieChat(spec):
            return (try? await sendCommand(spec, paneId: paneId).get())?.success == true
        case let .manageAgentWorkflows(spec):
            return (try? await sendCommand(spec, paneId: "").get())?.success == true
        case let .manageAgentSchedules(spec):
            return (try? await sendCommand(spec, paneId: "").get())?.success == true
        case let .manageWorkspaceRooms(spec):
            return (try? await sendCommand(spec, paneId: "").get())?.success == true
        case let .trustAgentHooks(spec):
            return (try? await sendCommand(spec, paneId: paneId).get())?.success == true
        case let .setAgentModelShortcuts(spec):
            return (try? await sendCommand(spec, paneId: paneId).get())?.success == true
        case let .agentModelControls(spec):
            return (try? await sendCommand(spec, paneId: paneId, timeout: AgentModelControls.commandTimeout).get())?.success == true
        case let .readDashboard(spec):
            return (try? await sendCommand(spec, paneId: "").get()) != nil
        case let .checkCtrlXAppUpdate(spec):
            return (try? await sendCommand(
                spec,
                paneId: "",
                timeout: CheckCtrlXAppUpdate.responseTimeout
            ).get())?.success == true
        case let .installCtrlXAppUpdate(spec):
            return (try? await sendCommand(
                spec,
                paneId: "",
                timeout: InstallCtrlXAppUpdate.responseTimeout
            ).get()) != nil
        case let .sendKeystroke(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .pasteTerminalText(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .expandCodexQuestions(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .cancelOperation(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .startTerminalStream(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .stopTerminalStream(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .createTmuxSession(spec):
            return (try? await sendCommand(spec, paneId: "").get()) != nil
        case let .listSessionDirectories(spec):
            return (try? await sendCommand(spec, paneId: "").get()) != nil
        case let .createSessionDirectory(spec):
            return (try? await sendCommand(spec, paneId: "").get()) != nil
        case let .browseFiles(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .controlSimulator(spec):
            return (try? await sendCommand(spec, paneId: paneId).get()) != nil
        case let .closeSimulator(spec):
            return (try? await sendCommand(spec, paneId: "").get()) != nil
        case let .browseSimulator(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .openPaneSimulator(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .browseBrowser(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .resizeTmuxPane(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .setSharedTerminalLayout(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .moveAgentTab(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .editSessionTabLayout(spec):
            return (try? await sendCommand(spec, paneId: "").get()) != nil
        case let .setYoloMode(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .markHandled(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .renameTmuxSession(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .setSessionDescription(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .setSessionColor(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .setSessionEmoji(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .setSessionPinned(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .setSessionState(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .setWindowName(spec):
            return (try? await sendCommand(spec, paneId: "", timeout: SetWindowName.commandTimeout, inputBinding: inputBinding).get()) != nil
        case let .syncAgentSessionTitle(spec):
            return (try? await sendCommand(spec, paneId: "", timeout: SyncAgentSessionTitle.commandTimeout, inputBinding: inputBinding).get()) != nil
        case let .moveTmuxWindows(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .splitTmuxPane(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .selectTmuxPane(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .selectTmuxWindow(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .selectTmuxSession(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .captureTmuxPane(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .createTmuxWindow(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .prepareAgentFork(spec):
            return (try? await sendCommand(spec, paneId: "", timeout: PrepareAgentFork.commandTimeout, inputBinding: inputBinding).get()) != nil
        case let .prepareSessionWorktree(spec):
            return await (try? sendCommand(spec, paneId: "").get()) != nil
        case let .forkAgentSession(spec):
            return (try? await sendCommand(spec, paneId: "", timeout: ForkAgentSession.commandTimeout, inputBinding: inputBinding).get()) != nil
        case let .retryAgentHandoffDelivery(spec):
            return (try? await sendCommand(spec, paneId: spec.paneID, inputBinding: inputBinding).get()) != nil
        case let .restartAgentSession(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .recoverWorkspacePane(spec):
            return (try? await sendCommand(spec, paneId: spec.paneID, inputBinding: inputBinding).get()) != nil
        case let .submitEditorContent(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .cancelEditorSession(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .sendRawInput(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        case let .checkRunningProcesses(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .killTmuxWindow(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .killTmuxSession(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .closeTerminalTab(spec):
            return (try? await sendCommand(spec, paneId: "", inputBinding: inputBinding).get()) != nil
        case let .sendDroppedFiles(spec):
            return (try? await sendCommand(spec, paneId: paneId, inputBinding: inputBinding).get()) != nil
        }
    }

    /// Request current session state from host
    @discardableResult
    public func requestSessionState() async -> Bool {
        guard state.isConnected else {
            logger.debug("Not connected, cannot request session state")
            return false
        }

        return await send(.requestSessionState)
    }

    /// Called when an egress tunnel frame arrives over an authenticated v2+CXP3 session.
    /// Must remain non-blocking (enqueue into a bounded channel) so receiveLoop never stalls.
    public var onEgressTunnelMessage: (@MainActor @Sendable (EgressTunnelMessage, UUID) -> Void)?

    /// Called whenever egress capabilities or session epoch reset (disconnect / reconnect / unpair).
    public var onEgressSessionReset: (@MainActor @Sendable (UUID) -> Void)?

    /// Called when the host's egress authorization state changes.
    public var onEgressAuthorizationChanged: (@MainActor @Sendable (Bool) -> Void)?

    /// Whether the active Relay + peer session supports egress tunneling over v2 + CXP3.
    public var canUseEgressTunnelTransport: Bool {
        isHostConnected
            && relaySupportsTransport
            && peerSupportsTransport
            && peerSupportsBinaryAttachments
            && localTransportHelloSent
            && hostSupportsEgressGateway
    }

    /// Current host connection epoch for egress stream fencing.
    public var currentHostConnectionEpoch: UUID {
        hostConnectionEpoch
    }

    /// Maximum payload chunk size negotiated for egress frames on this connection.
    public var egressMaxChunkBytes: Int {
        negotiatedTransportConfig.chunkBytes >= RelayTransportConfig.maximumChunkBytes
            ? EgressLimits.expandedChunkBytes
            : EgressLimits.defaultChunkBytes
    }

    /// Sends an egress tunnel frame strictly over v2 + CXP3 transport (never downgrades to legacy JSON).
    @discardableResult
    public func sendEgressTunnel(
        _ message: EgressTunnelMessage,
        expectedHostConnectionEpoch: UUID
    ) async -> Bool {
        guard canUseEgressTunnelTransport, matchesHostConnection(expectedHostConnectionEpoch) else {
            return false
        }
        return await sendEncrypted(.egressTunnel(message), expectedHostConnectionEpoch: expectedHostConnectionEpoch)
    }

    /// Send this viewer's peerHello to the host once the E2EE session is up.
    /// Called right after establishing E2EE on `.hostConnected`.
    private func sendPeerHello() async {
        let generation = connectionGeneration.current
        #if os(macOS)
            let egressClientCapable: Bool? = true
        #else
            let egressClientCapable: Bool? = nil
        #endif
        let hello = PeerHelloMessage(
            appVersion: VersionCompatibility.currentAppVersion,
            minRequiredPartnerVersion: VersionCompatibility.minRequiredHostVersion,
            quickPhraseSync: quickPhraseSync?.offer,
            supportsEgressClient: egressClientCapable
        )
        logger.info(
            "Sending peerHello to host",
            metadata: [
                "appVersion": "\(hello.appVersion)",
                "minRequiredPartnerVersion": "\(hello.minRequiredPartnerVersion)",
            ]
        )
        if await sendEncrypted(.peerHello(hello)), connectionGeneration.isCurrent(generation) {
            localTransportHelloSent = true
            quickPhraseSync?.didSendHello()
        }
    }

    /// Send push notification token to the relay server (iOS only).
    ///
    /// - Parameter token: The APNs device token as a hex string
    public func sendPushToken(_ token: String) async {
        pendingPushToken = token
        guard state.isConnected, viewerRegistrationConfirmed else { return }

        logger.info("Sending push token to relay server")
        let message = WebSocketMessage.registerPushToken(RegisterPushTokenMessage(deviceToken: token))
        await send(message)
    }

    /// Submit a structured response for a previously-emitted response request.
    /// The host matches `requestId` and calls `core.deliverResponse(...)`.
    /// Returns whether the submission was handed to the transport — a `false`
    /// means the answer did NOT leave the device (not connected, encryption
    /// refused, or the socket send failed) and the caller should surface that.
    @discardableResult
    public func submitAgentResponse(
        sessionId: String,
        pluginId: String,
        requestId: String,
        response: AgentResponse,
        inputBinding: ViewerWorkspaceInputBinding? = nil,
        notificationBinding: AgentNotificationBinding? = nil
    ) async -> Bool {
        guard state.isConnected else {
            logger.debug("Not connected, cannot submit agent response")
            return false
        }
        let expectedWorkspacePane: WorkspacePaneIdentity?
        do {
            let current = workspaceInputState.binding(paneID: sessionId)
            expectedWorkspacePane = try (inputBinding ?? current).expectedPane(current: current)
        } catch { return false }
        let message = AgentResponseSubmissionMessage(
            pairId: pairId ?? "",
            sessionId: sessionId,
            pluginId: pluginId,
            requestId: requestId,
            response: response,
            expectedWorkspacePane: expectedWorkspacePane,
            notificationBinding: notificationBinding
        )
        return await sendEncrypted(.agentResponseSubmission(message))
    }

    // MARK: - Private Methods

    private func startHandshakeRecovery() {
        if viewerRegistrationConfirmed, isHostConnected {
            handshakeRecovery.cancel()
            return
        }
        guard shouldReconnect, state.isConnected || state == .connecting, let socket = webSocketTask else { return }
        let generation = connectionGeneration.current
        handshakeRecovery.start(interval: handshakeRetryInterval) { [weak self, weak socket] attempt in
            guard
                let self, let socket, !Task.isCancelled, self.shouldReconnect,
                self.state.isConnected || self.state == .connecting,
                !self.viewerRegistrationConfirmed || !self.isHostConnected,
                self.webSocketTask === socket, self.connectionGeneration.isCurrent(generation)
            else { return }
            if attempt == 3 {
                guard !self.viewerRegistrationConfirmed || self.peerConnection != nil else { return }
                self.logger.warning("Host handshake timed out; replacing this Relay connection")
                await self.handleDisconnection(failedTask: socket, generation: generation)
                return
            }
            await self.sendViewerRegistration()
            guard !Task.isCancelled, self.webSocketTask === socket, self.connectionGeneration.isCurrent(generation) else { return }
            await self.sendPeerHello()
        }
    }

    private func performConnect() async {
        guard
            let serverURL, let pairId, let deviceId, let deviceName,
            let publicKey, let publicKeyId
        else {
            logger.error("Missing connection parameters")
            setState(.error("Missing connection parameters"))
            return
        }

        connectionGeneration.invalidate()
        let generation = connectionGeneration.current
        setState(.connecting)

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
            URLQueryItem(name: "pairId", value: pairId),
            URLQueryItem(name: "deviceType", value: "viewer"),
            URLQueryItem(name: "deviceId", value: deviceId),
            // Report our version so the relay's optional minimum-client-version
            // gate (issue #659) can refuse an out-of-date client on connect.
            URLQueryItem(name: "clientVersion", value: VersionCompatibility.currentAppVersion),
        ]

        guard let wsURL = components?.url else {
            logger.error("Failed to build WebSocket URL")
            setState(.error("Invalid server URL"))
            return
        }

        logger.info("Connecting to relay server as viewer: \(wsURL)")

        let session = URLSession(configuration: .default)
        urlSession = session

        var request = URLRequest(url: wsURL)
        let credentialGeneration = connectionGeneration.current
        do {
            @Dependency(RelayCredentials.self) var credentials
            try await credentials.authorize(&request, server: serverURL.absoluteString, pairID: pairId, role: "viewer")
        } catch {
            setState(.error(error.localizedDescription))
            return
        }
        guard connectionGeneration.isCurrent(credentialGeneration) else { return }
        let task = session.webSocketTask(with: request)
        webSocketTask = task
        task.resume()

        receiveTask = Task { [weak self] in
            await self?.receiveMessages(using: task, generation: generation)
        }

        // Register as viewer
        let registerMessage = WebSocketMessage.registerViewer(
            RegisterViewerMessage(
                pairId: pairId,
                deviceId: deviceId,
                deviceName: deviceName,
                publicKey: publicKey,
                publicKeyId: publicKeyId
            )
        )
        startHandshakeRecovery()
        guard await send(registerMessage, using: task, generation: generation) else { return }
        guard connectionGeneration.isCurrent(generation), webSocketTask === task else { return }

        // Transition to connected immediately. The server's viewerRegistered
        // response may be lost due to a race condition in Vapor's WebSocket
        // upgrade: the onUpgrade Task may not have set up onText handlers
        // before the client's registration frame arrives, causing it to be
        // silently consumed by the default no-op handler. We retry below
        // to handle this.
        setState(.connected)
        reconnectionAttempt = 0

        // Retry registration after a delay to handle server-side race condition.
        // Vapor calls onUpgrade from a Swift Concurrency Task, not directly on
        // the NIO event loop. On localhost, the client's registration frame can
        // arrive before that Task runs and sets up the onText handler. The server
        // handles duplicate registrations idempotently.
        registrationRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard
                !Task.isCancelled,
                let self,
                self.connectionGeneration.isCurrent(generation),
                self.webSocketTask === task
            else { return }
            self.logger.debug("Retrying registration (race condition mitigation)")
            await self.send(registerMessage, using: task, generation: generation)
        }

        pingTask = Task { [weak self] in
            await self?.pingLoop(using: task, generation: generation)
        }
    }

    private func sendViewerRegistration() async {
        guard
            let pairId,
            let deviceId,
            let deviceName,
            let publicKey,
            let publicKeyId
        else {
            logger.error("Missing connection parameters for Viewer registration refresh")
            return
        }

        await send(
            .registerViewer(
                RegisterViewerMessage(
                    pairId: pairId,
                    deviceId: deviceId,
                    deviceName: deviceName,
                    publicKey: publicKey,
                    publicKeyId: publicKeyId
                )
            )
        )
    }

    private func receiveMessages(
        using task: URLSessionWebSocketTask,
        generation: UInt64
    ) async {
        while !Task.isCancelled {
            guard connectionGeneration.isCurrent(generation), webSocketTask === task else { break }

            do {
                let message = try await task.receive()
                guard connectionGeneration.isCurrent(generation), webSocketTask === task else { break }
                await handleMessage(message, using: task, generation: generation)
            } catch {
                if !Task.isCancelled {
                    logger.error("WebSocket receive error: \(error)")
                    await handleDisconnection(failedTask: task, generation: generation)
                }
                break
            }
        }
    }

    private func handleMessage(
        _ message: URLSessionWebSocketTask.Message,
        using task: URLSessionWebSocketTask,
        generation: UInt64
    ) async {
        guard connectionGeneration.isCurrent(generation), webSocketTask === task else { return }
        // Any inbound frame proves the socket is alive; clear the keep-alive watchdog.
        awaitingPong = false
        livenessPolicy.receivedInboundFrame()
        inboundFrameCount &+= 1
        foregroundProbeTask?.cancel()
        foregroundProbeTask = nil

        foregroundProbeSendTask?.cancel()
        foregroundProbeSendTask = nil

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
                                    await self.handleWebSocketMessage(assembled, using: task, generation: generation)
                                }
                            } catch {
                                self.logger.error("Invalid Relay transport frame: \(error)")
                                await self.handleDisconnection(failedTask: task, generation: generation)
                            }
                        }) else {
                        await handleDisconnection(failedTask: task, generation: generation)
                        return
                    }
                }
                return
            }
            let wsMessage = try await messageDecoder.decode(data)
            guard connectionGeneration.isCurrent(generation), webSocketTask === task else { return }
            let size: Int
            if case let .encrypted(envelope) = wsMessage {
                size = envelope.payload.ciphertext.count
            } else {
                size = data.count
            }
            guard
                messageInbox.enqueue(wsMessage, bytes: size, handle: { [weak self] message in
                    await self?.handleWebSocketMessage(message, using: task, generation: generation)
                }) else {
                await handleDisconnection(failedTask: task, generation: generation)
                return
            }
        } catch {
            logger.error("Failed to decode WebSocket message: \(error)")
        }
    }

    private func handleWebSocketMessage(
        _ message: WebSocketMessage,
        using task: URLSessionWebSocketTask,
        generation: UInt64
    ) async {
        guard connectionGeneration.isCurrent(generation), webSocketTask === task else { return }
        // Decrypt encrypted messages first
        let decryptedMessage: WebSocketMessage
        if case .encrypted = message {
            guard let e2eeService else {
                logger.error("Received encrypted message but E2EE service not configured")
                return
            }
            do {
                decryptedMessage = try await peerTransport.decrypt(message, using: e2eeService)
            } catch RelayTransportError.missingBase {
                if await peerTransport.requestStateRecovery() {
                    await requestSessionState()
                }
                return
            } catch {
                logger.error("Failed to decrypt message: \(error)")
                return
            }
        } else {
            decryptedMessage = message
        }

        guard connectionGeneration.isCurrent(generation), webSocketTask === task else { return }

        switch decryptedMessage {
        case let .viewerRegistered(response):
            relaySupportsTransport = response.relayTransportVersion == RelayTransportFrame.version
            relayTransportConfig = response.relayTransportConfig
            await applyNegotiatedTransportConfig()
            guard connectionGeneration.isCurrent(generation), webSocketTask === task else { return }
            if response.success {
                logger.info("Successfully registered with relay server as viewer")

                viewerRegistrationConfirmed = true
                setState(.connected)
                connectedHostName = response.hostDeviceName
                startHandshakeRecovery()
                if let token = pendingPushToken {
                    await sendPushToken(token)
                    guard connectionGeneration.isCurrent(generation), webSocketTask === task else { return }
                }
                // `isHostConnected` is deliberately NOT set here — a mismatched host
                // would otherwise surface as "Connected" in the UI until peerHello
                // validation completes and flips state to `.error`. The flag is
                // raised only after a compatible peerHello arrives (below).

                // Establish E2EE session if host is connected and we have their public key.
                // The relay also fires `.hostConnected` in this case, which re-establishes
                // E2EE and drives the peerHello handshake — so we leave the handshake and
                // session state request to that path.
                if
                    let hostPublicKey = response.hostPublicKey,
                    let hostPublicKeyId = response.hostPublicKeyId,
                    let keyData = Data(base64Encoded: hostPublicKey),
                    let e2eeService,
                    let pairId {
                    do {
                        try await e2eeService.establishSession(
                            partnerPublicKey: keyData,
                            partnerKeyId: hostPublicKeyId,
                            pairId: pairId
                        )
                        partnerPublicKey = hostPublicKey
                        partnerPublicKeyId = hostPublicKeyId
                        logger.info("E2EE session established with host")

                        if let onPartnerKeyReceived {
                            await onPartnerKeyReceived(hostPublicKey, hostPublicKeyId)
                        }
                        quickPhraseSync?.refreshDeviceIdentity()
                    } catch {
                        logger.error("Failed to establish E2EE session: \(error)")
                    }
                }
            } else {
                logger.error("Registration failed: \(response.error ?? "Unknown error")")
                setState(.error(response.error ?? "Registration failed"))
                await disconnect()
            }

        case let .agentSessionStatus(status):
            logger.trace("Received agent session status from host")
            onAgentSessionStatus?(status)

        case let .pluginPresentations(presentations):
            logger.info("Received plugin presentations from host")
            onPluginPresentations?(presentations)

        case let .agentNotification(notification):
            logger.info("Received agent notification from host")
            onAgentNotification?(notification)

        case let .sessionState(sessionState):
            diagnosticSessionState = sessionState
            diagnosticSessionStateAt = Date()
            logger.info("Received session state from host")
            workspaceInputState.update(sessionState)
            hostSupportsTerminalPaste = sessionState.supportsTerminalPaste == true
            hostSupportsCodexQuestionAcknowledgement = sessionState.supportsCodexQuestionAcknowledgement == true
            hostSupportsDirectoryCreation = sessionState.supportsDirectoryCreation == true
            hostSupportsSessionWorktrees = sessionState.supportsSessionWorktrees == true
            hostSupportsFileBrowsing = sessionState.supportsFileBrowsing == true
            hostSupportsPaneFiles = sessionState.supportsPaneFiles == true
            fileTabs = sessionState.fileTabs ?? []
            resourceRooms = sessionState.independentResources?.rooms ?? []
            roomNotesRevision = sessionState.roomNotesRevision
            hostSupportsRoomNoteImages = sessionState.supportsRoomNoteImages == true
            hostSupportsRoomNoteCompletion = sessionState.supportsRoomNoteCompletion == true
            hostSupportsRoomNoteStatus = sessionState.supportsRoomNoteStatus == true
            hostSupportsRoomNoteDates = sessionState.supportsRoomNoteDates == true
            hostSupportsRoomNotePinning = sessionState.supportsRoomNotePinning == true
            hostSupportsRoomNoteSync = sessionState.supportsRoomNoteSync == true
            hostSupportsRoomNoteCatalog = sessionState.supportsRoomNoteCatalog == true
            hostSupportsArchivedAgents = sessionState.supportsArchivedAgents == true
            archivedAgentsRevision = sessionState.archivedAgentsRevision
            hostSupportsWorkspaceRooms = sessionState.supportsWorkspaceRooms == true
            hostWorkspaceRoomsRevision = sessionState.workspaceRoomsRevision
            hostRoomWorkflowVersion = sessionState.roomWorkflowProtocolVersion
            hostSupportsRemoteWorkflowModels = sessionState.supportsRemoteWorkflowModels == true
            hostSupportsWorkflowEnhancements = sessionState.supportsWorkflowEnhancements == true
            hostSupportsPresetMaxRounds = sessionState.supportsPresetMaxRounds == true
            hostSupportsWorkflowAcceptance = sessionState.supportsWorkflowAcceptance == true
            hostSupportsIndependentResources = sessionState.independentResources != nil
            hostSupportsResourceAuthorization = sessionState.supportsResourceAuthorization == true
            hostSupportsResourceRoomAttribution = sessionState.supportsResourceRoomAttribution == true
            hostSupportsRepositoryFileLinks = sessionState.supportsRepositoryFileLinks == true
            hostSupportsFileDownloads = sessionState.supportsFileDownloads == true
            hostFileDownloadChunkBytes = max(
                FileBrowserLimits.chunkBytes,
                min(sessionState.fileDownloadChunkBytes ?? FileBrowserLimits.chunkBytes, FileBrowserLimits.largeDownloadChunkBytes)
            )
            if let concurrency = sessionState.fileRequestConcurrencyLimit, concurrency >= FileBrowserLimits.expandedConcurrentRequests {
                fileRequests.configure(limit: FileBrowserLimits.expandedConcurrentRequests, reservedInteractiveSlots: 2)
            } else {
                fileRequests.configure(limit: FileBrowserLimits.maximumConcurrentRequests, reservedInteractiveSlots: 1)
            }
            hostSupportsFileUploads = sessionState.supportsFileUploads == true
            hostSupportsMarkdownEditing = sessionState.supportsMarkdownEditing == true
            hostSupportsWorkspaceClipboard = sessionState.supportsWorkspaceClipboard == true
            hostSupportsBrowserAudio = sessionState.supportsBrowserAudio == true
            hostSupportsBrowserSharing = sessionState.supportsBrowserSharing == true
            hostSupportsBrowserBookmarks = sessionState.supportsBrowserBookmarks == true
            hostSupportsBrowserExtensions = sessionState.supportsBrowserExtensions == true
            hostSupportsPaneBrowser = sessionState.supportsPaneBrowser == true
            hostSupportsBrowserStalePointerCleanup = sessionState.supportsBrowserStalePointerCleanup == true
            hostSupportsAgentImageInput = sessionState.supportsAgentImageInput == true
            browserTabs = sessionState.browserTabs ?? []
            hostSupportsSimulatorViewing = sessionState.supportsSimulatorViewing == true
            hostSupportsPaneSimulator = sessionState.supportsPaneSimulator == true
            hostSupportsPaneSimulatorCreation = sessionState.supportsPaneSimulatorCreation == true
            hostSupportsSimulatorClosing = sessionState.supportsSimulatorClosing == true
            hostSupportsAgentHookTrust = sessionState.supportsAgentHookTrust == true
            hostSupportsAgentModelControls = sessionState.supportsAgentModelControls == true
            hostSupportsSharedAgentModelShortcuts = sessionState.agentModelShortcuts != nil
            hostSupportsDashboard = sessionState.supportsDashboard == true
            hostAgentWorkflowVersion = sessionState.agentWorkflowVersion
            hostAgentScheduleVersion = sessionState.agentScheduleVersion
            hostSupportsAcknowledgeCompletedWorkflows = sessionState.supportsAcknowledgeCompletedWorkflows == true
            hostSupportsWorkflowDirectoryGuard = sessionState.supportsWorkflowDirectoryGuard == true
            let trimmedHome = sessionState.homeDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            hostHomeDirectory = trimmedHome.isEmpty ? nil : trimmedHome
            hostOrbieChatVersion = sessionState.orbieChatVersion
            hostAgentChatVersion = sessionState.agentChatVersion
            hostWorkflowAgentPluginIDs = Set(sessionState.workflowAgentPluginIDs ?? [])
            simulatorTabs = sessionState.simulatorTabs ?? []
            hostSupportsTerminalFit = sessionState.supportsTerminalFit == true
            hostSupportsPaneSplitSizing = sessionState.supportsPaneSplitSizing == true
            hostSupportsAgentForkInheritance = sessionState.supportsAgentForkInheritance == true
            hostSupportsAgentHandoff = sessionState.supportsAgentHandoff == true
            hostSupportsSameAgentContextFork = sessionState.supportsSameAgentContextFork == true
            hostSupportsAgentForkModelCustomization = sessionState.supportsAgentForkModelCustomization == true
            if sessionState.supportsAgentForkModelCustomization == true {
                hostAgentForkModelCustomizationPluginIDs = Set(sessionState.agentForkModelCustomizationPluginIDs ?? ["codex", "claude-code"])
            } else {
                hostAgentForkModelCustomizationPluginIDs = []
            }
            hostSupportsCtrlXAppUpdate = sessionState.supportsCtrlXAppUpdate == true
            hostSupportsCtrlXAppUpdateCheck = sessionState.supportsCtrlXAppUpdateCheck == true
            ctrlXAppUpdateState = sessionState.ctrlXAppUpdate
            hasReceivedSessionState = true
            onSessionState?(sessionState)

        case let .commandResponse(response):
            logger.info("Received command response from host")
            fileRequests.release(response.commandId)
            directoryRequests.release(response.commandId)
            timeoutTasks[response.commandId]?.cancel()
            timeoutTasks.removeValue(forKey: response.commandId)
            if let updateState = response.ctrlXAppUpdate {
                ctrlXAppUpdateState = updateState
            }
            if let handler = pendingCommands.removeValue(forKey: response.commandId) {
                if response.success {
                    handler(.success(response))
                } else {
                    handler(.failure(ViewerRelayClientError.commandFailed(response.error ?? "Unknown error")))
                }
            }

        case let .browserAudio(audio):
            guard case .encrypted = message else { return }
            if audio.isValid {
                browserAudioHandlers[audio.streamID]?(audio)
            }

        case let .terminalStream(streamMessage):
            logger.trace("Received terminal stream for pane \(streamMessage.paneId)")
            terminalStreamHandlers.deliver(streamMessage)

        case let .hostConnected(connectedMessage):
            if isHostConnected, connectedMessage.isSameConnection(as: peerConnection) {
                if let name = connectedMessage.deviceName {
                    connectedHostName = name
                }
                await sendPeerHello()
                return
            }
            if peerConnection == nil {
                handshakeRecovery.cancel()
            }
            if
                let previous = peerConnection,
                (previous.connectionID != nil && !connectedMessage.isSameConnection(as: previous))
                || previous.publicKey != connectedMessage.publicKey || previous.publicKeyId != connectedMessage.publicKeyId {
                handshakeRecovery.cancel()
            }
            isHostConnected = false
            localTransportHelloSent = false
            resetFileUploads()
            peerConnection = connectedMessage
            startHandshakeRecovery()
            resetBrowserState()
            resetCtrlXAppUpdate()
            hostSupportsTerminalPaste = false
            workspaceInputState.invalidate()
            hostSupportsCodexQuestionAcknowledgement = false
            hostSupportsDirectoryCreation = false
            hostSupportsSessionWorktrees = false
            hostSupportsFileBrowsing = false
            hostSupportsRepositoryFileLinks = false
            hostSupportsFileDownloads = false
            hostSupportsTerminalFit = false
            hostSupportsPaneSplitSizing = false
            hostSupportsAgentForkInheritance = false
            hostSupportsAgentHandoff = false
            hostSupportsSameAgentContextFork = false
            hostSupportsAgentForkModelCustomization = false
            hostAgentForkModelCustomizationPluginIDs = []
            logger.info("Host device connected")
            hostSubscriptionInactive = false

            // `isHostConnected` is NOT flipped to true here — it is set only after
            // the host's peerHello arrives and passes the compatibility check.
            // Otherwise the UI would flash "Connected" before the handshake resolves
            // on a version mismatch.

            // Establish E2EE, then send our peerHello. Session state is requested only
            // after the host's peerHello arrives and passes the compatibility check;
            // that happens in the `.peerHello` case below.
            let hostPublicKey = connectedMessage.publicKey
            let hostPublicKeyId = connectedMessage.publicKeyId
            var e2eeReady = false
            if
                let keyData = Data(base64Encoded: hostPublicKey),
                let e2eeService,
                let pairId {
                do {
                    try await e2eeService.establishSession(
                        partnerPublicKey: keyData,
                        partnerKeyId: hostPublicKeyId,
                        pairId: pairId
                    )
                    partnerPublicKey = hostPublicKey
                    partnerPublicKeyId = hostPublicKeyId
                    e2eeReady = true
                    logger.info("E2EE session established with host on connect notification")

                    if let onPartnerKeyReceived {
                        await onPartnerKeyReceived(hostPublicKey, hostPublicKeyId)
                    }
                    quickPhraseSync?.refreshDeviceIdentity()
                } catch {
                    logger.error("Failed to establish E2EE session: \(error)")
                }
            }
            if e2eeReady {
                await sendPeerHello()
            }

        case let .peerHello(peerHello):
            // Registration refreshes may repeat hello while chunks are in flight.
            // Socket/Host presence changes own the transport lifetime.
            if !isHostConnected {
                resetFileUploads(resetTransport: false)
                resetBrowserState()
                resetCtrlXAppUpdate()
                hostSupportsTerminalPaste = false
                workspaceInputState.invalidate()
                hostSupportsCodexQuestionAcknowledgement = false
                hostSupportsDirectoryCreation = false
                hostSupportsSessionWorktrees = false
                hostSupportsFileBrowsing = false
                hostSupportsRepositoryFileLinks = false
                hostSupportsFileDownloads = false
                hostSupportsTerminalFit = false
                hostSupportsPaneSplitSizing = false
                hostSupportsAgentForkInheritance = false
                hostSupportsAgentHandoff = false
                hostSupportsSameAgentContextFork = false
            }
            logger.info(
                "Received peerHello from host",
                metadata: ["appVersion": "\(peerHello.appVersion)"]
            )
            if
                let mismatch = VersionCompatibility.checkCompatibility(
                    partnerAppVersion: peerHello.appVersion,
                    partnerMinRequiredOurVersion: peerHello.minRequiredPartnerVersion,
                    partnerRole: .host
                ) {
                await handleVersionMismatch(mismatch)
                return
            }
            // Compatible — now safe to surface the host as connected and ask for state.
            isHostConnected = true
            startHandshakeRecovery()
            if case .encrypted = message {
                peerSupportsTransport = peerHello.relayTransportVersion == RelayTransportFrame.version
                peerMaxTransportChunkBytes = peerHello.maxRelayTransportChunkBytes
                peerSupportsBinaryAttachments = peerHello.supportsBinaryAttachments == true
                hostSupportsEgressGateway = peerHello.supportsEgressGateway == true
                quickPhraseSync?.receiveHello(peerHello.quickPhraseSync)
            }
            await applyNegotiatedTransportConfig()
            guard connectionGeneration.isCurrent(generation), webSocketTask === task else { return }
            await requestSessionState()

        case let .quickPhraseSync(payload):
            guard case .encrypted = message, isHostConnected else { return }
            quickPhraseSync?.receive(payload)

        case let .egressTunnel(egress):
            guard case .encrypted = message, canUseEgressTunnelTransport else { return }
            if case let .policyUpdate(authorized) = egress.operation {
                hostEgressAuthorized = authorized
                onEgressAuthorizationChanged?(authorized)
            }
            onEgressTunnelMessage?(egress, hostConnectionEpoch)

        case .hostDisconnected:
            if viewerRegistrationConfirmed {
                handshakeRecovery.cancel()
            }
            resetFileUploads()
            resetBrowserState()
            resetCtrlXAppUpdate()
            hostSupportsTerminalPaste = false
            workspaceInputState.invalidate()
            hostSupportsCodexQuestionAcknowledgement = false
            hostSupportsDirectoryCreation = false
            hostSupportsSessionWorktrees = false
            hostSupportsFileBrowsing = false
            hostSupportsRepositoryFileLinks = false
            hostSupportsFileDownloads = false
            hostSupportsTerminalFit = false
            hostSupportsPaneSplitSizing = false
            hostSupportsAgentForkInheritance = false
            hostSupportsAgentHandoff = false
            hostSupportsSameAgentContextFork = false
            hostSupportsAgentForkModelCustomization = false
            hostAgentForkModelCustomizationPluginIDs = []
            quickPhraseSync?.reset()
            logger.info("Host device disconnected")
            isHostConnected = false
            connectedHostName = nil
            await onHostDisconnected?()

        case .hostSubscriptionInactive:
            handshakeRecovery.cancel()
            resetFileUploads()
            resetBrowserState()
            resetCtrlXAppUpdate()
            hostSupportsTerminalPaste = false
            workspaceInputState.invalidate()
            hostSupportsCodexQuestionAcknowledgement = false
            hostSupportsDirectoryCreation = false
            hostSupportsSessionWorktrees = false
            hostSupportsFileBrowsing = false
            hostSupportsRepositoryFileLinks = false
            hostSupportsFileDownloads = false
            hostSupportsTerminalFit = false
            hostSupportsPaneSplitSizing = false
            hostSupportsAgentForkInheritance = false
            hostSupportsAgentHandoff = false
            hostSupportsSameAgentContextFork = false
            hostSupportsAgentForkModelCustomization = false
            hostAgentForkModelCustomizationPluginIDs = []
            quickPhraseSync?.reset()
            logger.info("Host blocked: subscription inactive")
            hostSubscriptionInactive = true
            isHostConnected = false

        case .unpaired:
            logger.info("Pairing removed by the other side")
            shouldReconnect = false
            await cleanupConnection()
            setState(.disconnected)
            await onUnpaired?()

        case .ping:
            await send(.pong)

        case .pong:
            break

        case let .relayTransportConfig(config):
            guard relaySupportsTransport, connectionGeneration.isCurrent(generation), webSocketTask === task else { return }
            relayTransportConfig = config
            await applyNegotiatedTransportConfig()

        case let .roomsChanged(change):
            guard connectionGeneration.isCurrent(generation), webSocketTask === task else { return }
            onRoomsChanged?(change.revision)

        case let .pushTokenRegistered(response):
            if response.success {
                logger.info("Push token registered successfully with server")
            } else {
                logger.error("Failed to register push token: \(response.error ?? "Unknown error")")
            }

        case let .error(errorMessage):
            if let failure = errorMessage.relayAccess {
                shouldReconnect = false
                isHostConnected = false
                connectedHostName = nil
                await cleanupConnection()
                await onTransportInterrupted?()
                setState(.error(failure.message))
                relayAccessRestriction = failure
                scheduleRelayAccessRecovery(failure)
            } else if errorMessage.code == ErrorMessage.invalidPairCode {
                logger.info("Received INVALID_PAIR error, treating as unpair")
                shouldReconnect = false
                await cleanupConnection()
                setState(.disconnected)
                await onUnpaired?()
            } else if errorMessage.code == ErrorMessage.clientTooOldCode {
                // The relay's server-side version gate refused us (issue #659).
                // Stop reconnecting and KEEP the message visible: calling
                // `disconnect()` here resets the state to `.disconnected` and
                // hides the "please update" text — reproducing the opaque
                // disconnect the gate exists to replace. Mirrors the terminal
                // handling in `handleVersionMismatch`.
                logger.error("Relay rejected our version: \(errorMessage.message)")
                shouldReconnect = false
                await cleanupConnection()
                setState(.error(errorMessage.message))
            } else {
                logger.error("Server error: \(errorMessage.message)")
                if !errorMessage.recoverable {
                    setState(.error(errorMessage.message))
                    await disconnect()
                }
            }

        default:
            logger.debug("Received unhandled message type")
        }
    }

    /// Returns whether the frame was handed to the transport — callers that
    /// promise delivery feedback (e.g. notification action submissions) branch
    /// on it; fire-and-forget callers discard it.
    @discardableResult
    private func send(_ message: WebSocketMessage) async -> Bool {
        let generation = connectionGeneration.current
        guard let task = webSocketTask else {
            logger.debug("No WebSocket task, cannot send message")
            return false
        }
        return await send(message, using: task, generation: generation)
    }

    @discardableResult
    private func send(
        _ message: WebSocketMessage,
        using task: URLSessionWebSocketTask,
        generation: UInt64,
        trafficClass: RelayTrafficClass? = nil
    ) async -> Bool {
        guard connectionGeneration.isCurrent(generation), webSocketTask === task else {
            return false
        }

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(message)
            guard data.count <= RelayPayloadLimits.maxWebSocketFrameBytes else {
                logger.error(
                    "Refusing oversized WebSocket frame: \(data.count) bytes exceeds \(RelayPayloadLimits.maxWebSocketFrameBytes)"
                )
                return false
            }
            activeSendCount += 1
            activeSendBytes += data.count
            recordSendQueue()
            defer {
                activeSendCount -= 1
                activeSendBytes -= data.count
                recordSendQueue()
            }
            let sendStart = ContinuousClock.now
            defer {
                TerminalTransportMetrics.shared.recordDuration(.webSocketSend, since: sendStart)
            }
            guard connectionGeneration.isCurrent(generation), webSocketTask === task else {
                return false
            }
            try await task.send(.data(data))
            if let trafficClass {
                RelayTrafficMetrics.shared.recordWire(trafficClass, bytes: data.count)
            }
            guard connectionGeneration.isCurrent(generation), webSocketTask === task else {
                return false
            }
            return true
        } catch {
            logger.error("Failed to send WebSocket message: \(error)")
            await handleDisconnection(failedTask: task, generation: generation)
            return false
        }
    }

    // MARK: - Version Compatibility

    /// Handles a detected version mismatch by stopping reconnects and surfacing an error.
    /// The mismatch itself is computed by `VersionCompatibility.checkCompatibility`;
    /// only the user-facing messaging and state transition are viewer-specific.
    private func handleVersionMismatch(_ mismatch: VersionCompatibility.VersionMismatch) async {
        let hostLabel = connectedHostName ?? "the host"
        let message: String
        switch mismatch {
        case let .weAreTooOld(required):
            message = "This app is out of date. \(hostLabel) requires version \(required) or later. Please update."
        case let .partnerTooOld(partnerVersion):
            let versionText = partnerVersion.isEmpty ? "an older version" : "version \(partnerVersion)"
            message = "\(hostLabel) is running \(versionText) and cannot connect. Ask the host to update."
        }

        logger.error("Version mismatch with host: \(message)")
        shouldReconnect = false
        versionMismatch = mismatch
        await cleanupConnection()
        setState(.error(message))
    }

    /// Encrypts and sends a message that should be encrypted.
    /// Fails closed if E2EE session is not established - will not send unencrypted.
    /// Returns whether the encrypted frame was handed to the transport.
    @discardableResult
    private func sendEncrypted(_ message: WebSocketMessage, expectedHostConnectionEpoch: UUID? = nil) async -> Bool {
        let generation = connectionGeneration.current
        guard let task = webSocketTask else {
            logger.debug("No WebSocket task, cannot send encrypted message")
            return false
        }
        return await sendEncrypted(message, using: task, generation: generation, expectedHostConnectionEpoch: expectedHostConnectionEpoch)
    }

    @discardableResult
    private func sendEncrypted(
        _ message: WebSocketMessage,
        using task: URLSessionWebSocketTask,
        generation: UInt64,
        expectedHostConnectionEpoch: UUID? = nil,
        legacyRenameBinding: ViewerWorkspaceInputBinding? = nil
    ) async -> Bool {
        guard
            connectionGeneration.isCurrent(generation),
            webSocketTask === task,
            matchesHostConnection(expectedHostConnectionEpoch),
            let e2eeService,
            await e2eeService.isSessionEstablished
        else {
            logger.error("E2EE session not established, refusing to send sensitive message")
            return false
        }

        if case .egressTunnel = message {
            guard
                relaySupportsTransport,
                peerSupportsTransport,
                peerSupportsBinaryAttachments,
                localTransportHelloSent,
                hostSupportsEgressGateway
            else {
                logger.warning("Refusing egressTunnel frame without negotiated v2 + CXP3 + egress capability")
                return false
            }
        }

        if relaySupportsTransport, peerSupportsTransport, localTransportHelloSent, message.shouldEncrypt, message.messageType != "peerHello" {
            let waitForForwarding: Bool
            if case let .command(command) = message {
                waitForForwarding = command.command.requiresResponse
            } else {
                waitForForwarding = true
            }
            await peerTransport.setOnFailure { [weak self, weak task] in
                guard let self, let task else { return }
                await self.handleDisconnection(failedTask: task, generation: generation)
            }
            let transfer = await peerTransport.enqueue(message, isValid: { @MainActor [weak self, weak task] in
                guard
                    let self, let task, self.connectionGeneration.isCurrent(generation), self.webSocketTask === task,
                    self.matchesHostConnection(expectedHostConnectionEpoch) else { return false }
                if
                    let legacyRenameBinding, case let .command(command) = message, case let .setWindowName(rename) = command.command,
                    self.workspaceInputState.windowBinding(target: rename.windowId) != legacyRenameBinding {
                    return false
                }
                if
                    case let .command(command) = message, case let .markHandled(spec) = command.command,
                    spec.isConditional, !self.workspaceInputState.supportsConditionalMarkHandled {
                    return false
                }
                if
                    case let .command(command) = message, case let .markHandled(spec) = command.command,
                    spec.requiresCompletionIDCapability, !self.hostSupportsAcknowledgeCompletedWorkflows {
                    return false
                }
                if
                    case let .command(command) = message, case let .manageAgentWorkflows(spec) = command.command,
                    spec.operation.requiresAcknowledgeCompletedCapability, !self.hostSupportsAcknowledgeCompletedWorkflows {
                    return false
                }
                if
                    case let .command(command) = message,
                    case .setWindowName = command.command,
                    !self.workspaceInputState.supportsGuardedAgentControl {
                    return false
                }
                if
                    case let .command(command) = message,
                    case .syncAgentSessionTitle = command.command,
                    !self.workspaceInputState.supportsGuardedAgentControl {
                    return false
                }
                return true
            }, waitForForwarding: waitForForwarding, encode: { data in
                try await e2eeService.encrypt(data)
            }, send: { @MainActor [weak self, weak task] data in
                guard
                    let self, let task, self.connectionGeneration.isCurrent(generation), self.webSocketTask === task,
                    self.matchesHostConnection(expectedHostConnectionEpoch) else { return false }
                if
                    let legacyRenameBinding, case let .command(command) = message, case let .setWindowName(rename) = command.command,
                    self.workspaceInputState.windowBinding(target: rename.windowId) != legacyRenameBinding {
                    return false
                }
                if
                    case let .command(command) = message, case let .markHandled(spec) = command.command,
                    spec.isConditional, !self.workspaceInputState.supportsConditionalMarkHandled {
                    return false
                }
                if
                    case let .command(command) = message, case let .markHandled(spec) = command.command,
                    spec.requiresCompletionIDCapability, !self.hostSupportsAcknowledgeCompletedWorkflows {
                    return false
                }
                if
                    case let .command(command) = message, case let .manageAgentWorkflows(spec) = command.command,
                    spec.operation.requiresAcknowledgeCompletedCapability, !self.hostSupportsAcknowledgeCompletedWorkflows {
                    return false
                }
                if
                    case let .command(command) = message,
                    case .setWindowName = command.command,
                    !self.workspaceInputState.supportsGuardedAgentControl {
                    return false
                }
                if
                    case let .command(command) = message,
                    case .syncAgentSessionTitle = command.command,
                    !self.workspaceInputState.supportsGuardedAgentControl {
                    return false
                }
                do { try await task.send(.data(data))
                    return true
                } catch { return false }
            })
            return await withTaskCancellationHandler { await transfer.value } onCancel: { transfer.cancel() }
        }

        do {
            let encryptedMessage = try await RelayPeerTransport.encryptLegacy(message, using: e2eeService)
            guard
                connectionGeneration.isCurrent(generation), webSocketTask === task,
                matchesHostConnection(expectedHostConnectionEpoch) else {
                return false
            }
            if
                case let .command(command) = message, case let .markHandled(spec) = command.command,
                spec.isConditional, !workspaceInputState.supportsConditionalMarkHandled {
                return false
            }
            if
                case let .command(command) = message, case let .markHandled(spec) = command.command,
                spec.requiresCompletionIDCapability, !hostSupportsAcknowledgeCompletedWorkflows {
                return false
            }
            if
                case let .command(command) = message, case let .manageAgentWorkflows(spec) = command.command,
                spec.operation.requiresAcknowledgeCompletedCapability, !hostSupportsAcknowledgeCompletedWorkflows {
                return false
            }
            if
                case let .command(command) = message,
                case .setWindowName = command.command,
                !workspaceInputState.supportsGuardedAgentControl {
                return false
            }
            if
                case let .command(command) = message,
                case .syncAgentSessionTitle = command.command,
                !workspaceInputState.supportsGuardedAgentControl {
                return false
            }
            if
                let legacyRenameBinding, case let .command(command) = message, case let .setWindowName(rename) = command.command,
                workspaceInputState.windowBinding(target: rename.windowId) != legacyRenameBinding {
                return false
            }
            return await send(encryptedMessage, using: task, generation: generation, trafficClass: message.trafficClass)
        } catch {
            logger.error("Failed to encrypt message: \(error)")
            return false
        }
    }

    private func matchesHostConnection(_ expectedEpoch: UUID?) -> Bool {
        expectedEpoch.map { isHostConnected && hostConnectionEpoch == $0 } ?? true
    }

    private func recordSendQueue() {
        TerminalTransportMetrics.shared.recordQueue(
            .webSocketSend,
            id: "viewer:\(pairId ?? "unpaired")",
            depth: activeSendCount,
            bytes: activeSendBytes
        )
    }

    private func pingLoop(
        using task: URLSessionWebSocketTask,
        generation: UInt64
    ) async {
        var isFirstRound = true
        while
            !Task.isCancelled,
            state.isConnected,
            connectionGeneration.isCurrent(generation),
            webSocketTask === task {
            // Idle period between keep-alive pings.
            let jitter = isFirstRound ? initialPingJitterSeconds : 0
            isFirstRound = false
            try? await Task.sleep(for: .seconds(pingIntervalSeconds + jitter))
            guard
                !Task.isCancelled,
                state.isConnected,
                connectionGeneration.isCurrent(generation),
                webSocketTask === task
            else { break }

            awaitingPong = true
            guard await send(.ping, using: task, generation: generation) else { break }

            // Wait for the server's pong (or any other inbound frame) to clear the flag.
            try? await Task.sleep(for: .seconds(pongTimeoutSeconds))
            guard
                !Task.isCancelled,
                state.isConnected,
                connectionGeneration.isCurrent(generation),
                webSocketTask === task
            else { break }

            if awaitingPong {
                if livenessPolicy.missedRound() {
                    logger.warning(
                        "No inbound frame for \(livenessPolicy.consecutiveMissedRounds) keepalive rounds — forcing reconnect"
                    )
                    await handleDisconnection(failedTask: task, generation: generation)
                    break
                }
                logger.notice(
                    "No inbound frame for one keepalive round; waiting for confirmation"
                )
            }
        }
    }

    /// A small stable offset keeps this iPhone's host sockets from probing on
    /// the same MainActor turn. Short test intervals intentionally use no jitter.
    private var initialPingJitterSeconds: Int {
        guard pingIntervalSeconds >= 5, let pairId else { return 0 }
        let checksum = pairId.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 0x7FFFFFFF }
        return checksum % 5
    }

    private func handleDisconnection(
        failedTask: URLSessionWebSocketTask,
        generation: UInt64,
        reconnectImmediately: Bool = false
    ) async {
        // A delayed receive/send failure from an old socket must never tear down
        // its replacement.
        guard connectionGeneration.isCurrent(generation), webSocketTask === failedTask else {
            return
        }

        isHostConnected = false
        connectedHostName = nil
        await cleanupConnection()
        let cleanupGeneration = connectionGeneration.current
        await onTransportInterrupted?()

        guard shouldReconnect, connectionGeneration.isCurrent(cleanupGeneration) else { return }

        if reconnectImmediately {
            reconnectionAttempt = 0
            await performConnect()
            return
        }

        reconnectionAttempt += 1
        // Exponential backoff: 1s, 2s, 4s, 8s, ... capped at maxBackoffDelay
        let exponent = min(reconnectionAttempt - 1, 20)
        let delay = min(maxBackoffDelay, Int(pow(2, Double(exponent))))
        setState(.reconnecting(attempt: reconnectionAttempt))
        if reconnectionAttempt <= 10 {
            logger.info("Reconnecting in \(delay) seconds (attempt \(reconnectionAttempt))")
        } else {
            logger.debug("Reconnecting in \(delay) seconds (attempt \(reconnectionAttempt))")
        }

        reconnectionTask = Task { @MainActor [weak self] in
            guard let self else { return }

            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }

            guard self.shouldReconnect else { return }

            await self.performConnect()
        }
    }

    private func cleanupConnection() async {
        isHostConnected = false
        connectedHostName = nil
        handshakeRecovery.cancel()
        localTransportHelloSent = false
        messageInbox.reset()
        relaySupportsTransport = false
        relayTransportConfig = nil
        viewerRegistrationConfirmed = false
        resetFileUploads()
        resetBrowserState()
        resetCtrlXAppUpdate()
        hostSupportsTerminalPaste = false
        workspaceInputState.invalidate()
        hostSupportsCodexQuestionAcknowledgement = false
        hostSupportsDirectoryCreation = false
        hostSupportsSessionWorktrees = false
        hostSupportsFileBrowsing = false
        hostSupportsRepositoryFileLinks = false
        hostSupportsFileDownloads = false
        hostSupportsTerminalFit = false
        hostSupportsPaneSplitSizing = false
        hostSupportsAgentForkInheritance = false
        hostSupportsAgentHandoff = false
        hostSupportsSameAgentContextFork = false
        quickPhraseSync?.reset()
        connectionGeneration.invalidate()
        awaitingPong = false
        livenessPolicy.receivedInboundFrame()

        receiveTask?.cancel()
        receiveTask = nil

        pingTask?.cancel()
        pingTask = nil

        foregroundProbeTask?.cancel()
        foregroundProbeTask = nil

        foregroundProbeSendTask?.cancel()
        foregroundProbeSendTask = nil

        reconnectionTask?.cancel()
        reconnectionTask = nil

        registrationRetryTask?.cancel()
        registrationRetryTask = nil

        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil

        urlSession?.invalidateAndCancel()
        urlSession = nil

        for (_, task) in timeoutTasks {
            task.cancel()
        }
        timeoutTasks.removeAll()

        for (_, handler) in pendingCommands {
            handler(.failure(ViewerRelayClientError.notConnected))
        }
        pendingCommands.removeAll()
        for task in commandSendTasks.values {
            task.cancel()
        }
        commandSendTasks.removeAll()
    }

    private func resetFileUploads(resetTransport: Bool = true) {
        if resetTransport {
            fileRequests.reset()
            directoryRequests.reset()
            roomNotesRevision = nil
            hostSupportsRoomNoteImages = false
            hostSupportsRoomNoteCompletion = false
            hostSupportsRoomNoteStatus = false
            hostSupportsRoomNoteDates = false
            hostSupportsRoomNotePinning = false
            hostSupportsRoomNoteSync = false
            hostSupportsRoomNoteCatalog = false
            roomNotesCache.reset()
            hostSupportsArchivedAgents = false
            archivedAgentsRevision = nil
            archivedAgentsCache.reset()
            hostSupportsWorkspaceRooms = false
            hostWorkspaceRoomsRevision = nil
            hostRoomWorkflowVersion = nil
            hostSupportsRemoteWorkflowModels = false
            hostSupportsWorkflowEnhancements = false
            hostSupportsPresetMaxRounds = false
            hostSupportsWorkflowAcceptance = false
            hostSupportsResourceRoomAttribution = false
            sharedReads.reset()
            readCache.reset()
            let retiredTransport = peerTransport
            peerTransport = RelayPeerTransport()
            Task { await retiredTransport.reset() }
            peerConnection = nil
            hostConnectionEpoch = UUID()
            hostSupportsEgressGateway = false
            if hostEgressAuthorized {
                hostEgressAuthorized = false
                onEgressAuthorizationChanged?(false)
            }
            onEgressSessionReset?(hostConnectionEpoch)
        }
        peerSupportsTransport = false
        peerMaxTransportChunkBytes = nil
        peerSupportsBinaryAttachments = false
        hostSupportsEgressGateway = false
        hostFileDownloadChunkBytes = FileBrowserLimits.chunkBytes
        negotiatedTransportConfig = .legacyDefault
        fileRequests.configure(limit: FileBrowserLimits.maximumConcurrentRequests, reservedInteractiveSlots: 1)
        hostSupportsFileUploads = false
        hostSupportsMarkdownEditing = false
        hostSupportsPaneFiles = false
    }

    private func applyNegotiatedTransportConfig() async {
        let negotiated = RelayTransportConfig.negotiate(
            relay: relaySupportsTransport ? relayTransportConfig : nil,
            peerMaxChunkBytes: peerSupportsTransport ? peerMaxTransportChunkBytes : nil
        )
        negotiatedTransportConfig = negotiated
        let binaryAttachments = relaySupportsTransport && peerSupportsTransport && peerSupportsBinaryAttachments
        await peerTransport.configure(negotiated, binaryAttachments: binaryAttachments)
        messageInbox.setMaximumBytes((negotiated.isExpanded ? 8 : 4) * RelayTransportFrame.maximumMessageBytes)
    }

    private func resetBrowserState() {
        hasReceivedSessionState = false
        hostSupportsBrowserAudio = false
        browserAudioHandlers.removeAll()
        hostSupportsWorkspaceClipboard = false
        hostSupportsBrowserSharing = false
        hostSupportsBrowserBookmarks = false
        hostSupportsBrowserExtensions = false
        hostSupportsBrowserStalePointerCleanup = false
        hostSupportsSimulatorViewing = false
        hostSupportsPaneSimulator = false
        hostSupportsPaneSimulatorCreation = false
        hostSupportsSimulatorClosing = false
        hostSupportsAgentHookTrust = false
        hostSupportsAgentModelControls = false
        hostSupportsSharedAgentModelShortcuts = false
        hostSupportsDashboard = false
        hostAgentWorkflowVersion = nil
        hostAgentScheduleVersion = nil
        hostSupportsAcknowledgeCompletedWorkflows = false
        hostSupportsWorkflowDirectoryGuard = false
        hostHomeDirectory = nil
        hostOrbieChatVersion = nil
        hostAgentChatVersion = nil
        hostWorkflowAgentPluginIDs = []
        hostSupportsPaneBrowser = false
        hostSupportsAgentImageInput = false
    }

    private func resetCtrlXAppUpdate() {
        hostSupportsCtrlXAppUpdate = false
        hostSupportsCtrlXAppUpdateCheck = false
        ctrlXAppUpdateState = nil
    }
}

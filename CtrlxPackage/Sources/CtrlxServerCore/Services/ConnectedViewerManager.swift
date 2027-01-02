import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Logging

/// Manages connections to all paired viewers.
///
/// This class coordinates multiple `ConnectedViewer` instances, handling
/// connection lifecycle, event routing, and command dispatch to all connected viewers.
@Observable
@MainActor
final public class ConnectedViewerManager {
    package nonisolated let terminalConnections = HostTerminalConnections()
    private var terminalRuntime: TerminalStreamService?
    private var terminalExecutor: TmuxCommandExecutor?
    private var egressGateway: HostEgressGateway?

    package func configureTerminalRuntime(_ runtime: TerminalStreamService, executor: TmuxCommandExecutor) {
        terminalRuntime = runtime
        terminalExecutor = executor
        for connection in connections.values {
            connection.configureTerminalRuntime(runtime, executor: executor, connections: terminalConnections)
        }
    }

    package func configureEgressGateway(_ gateway: HostEgressGateway) {
        egressGateway = gateway
        for (viewerID, connection) in connections {
            connection.configureEgressGateway(gateway) { [weak self] publicKey, publicKeyID in
                self?.isViewerEgressAuthorized(viewerID: viewerID, publicKey: publicKey, publicKeyID: publicKeyID) ?? false
            }
        }
    }

    /// Returns the live authenticated egress-client handshake state for `viewerID`.
    public func liveEgressClientState(for viewerID: String) -> LiveEgressClientState {
        connections[viewerID]?.liveEgressClientState ?? .disconnected
    }

    /// Verifies the live authenticated egress-client handshake state directly against
    /// `HostTerminalConnection` for `viewerID` before committing a legacy confirmation.
    public func verifiedLiveEgressClientState(for viewerID: String) async -> LiveEgressClientState {
        guard let connection = connections[viewerID] else { return .disconnected }
        return await connection.verifiedLiveEgressClientState()
    }

    /// Pushes an updated egress authorization decision for `viewerID` without reconnecting.
    public func refreshEgressAuthorization(for viewerID: String) async {
        await connections[viewerID]?.refreshEgressAuthorization()
    }

    private func isViewerEgressAuthorized(viewerID: String, publicKey: String, publicKeyID: String) -> Bool {
        guard let viewer = settings?.getPairing(id: viewerID), viewer.isEgressAuthorized else {
            return false
        }
        return viewer.partnerPublicKey == publicKey && viewer.partnerPublicKeyId == publicKeyID
    }

    // MARK: - Properties

    private let logger = Logger(label: "com.jicezeng.ctrlx.connectedviewermanager")

    /// Active connections keyed by pairId
    private var connections: [String: ConnectedViewer] = [:]

    /// The app settings
    private weak var settings: AppSettings?

    /// E2EE service for creating device-specific services
    private let e2eeService: E2EEService

    /// Stored key pair for E2EE
    private let keyPair: StoredKeyPair

    /// This Mac's advertised device name (overridable in E2E for deterministic screenshots).
    @ObservationIgnored
    @Dependency(DeviceNameClient.self) private var deviceNameClient

    // MARK: - Public Callbacks

    /// Called when a command is received from any viewer.
    /// Parameters are the viewer pair ID and command.
    /// Returns nil if the command sends its own response.
    package var onTerminalLayoutChanged: (@MainActor @Sendable () async -> Void)?
    package var onTerminalSelectionChanged: (@MainActor @Sendable () async -> Void)?
    public var onCommand: (@MainActor @Sendable (String, CommandMessage) async -> CommandResponseMessage?)?
    /// Called after a viewer's connection-owned file upload finishes successfully.
    package var onFileUploadFinished: (@MainActor @Sendable (String, UUID?) -> Void)?

    /// Called when session state is requested by any viewer
    public var onSessionStateRequest: (@Sendable () async -> SessionStateMessage)?
    /// Captures the Host's current session-activity revision right before building a snapshot.
    package var onWillBuildSessionState: (@MainActor @Sendable () -> UInt64)?
    /// Called ONLY when a snapshot is broadcast to all connected viewers, carrying the
    /// activity revision captured when that snapshot was built.
    package var onDidBroadcastSessionState: (@MainActor @Sendable (UInt64) -> Void)?
    private var sessionStateBuild: Task<(snapshot: SessionStateMessage, generation: UInt64, activityRevision: UInt64, statusGeneration: UInt64), Never>?
    private var stateBroadcast: Task<Void, Never>?
    private var stateBroadcastRequested = false
    private var broadcastRequestGeneration: UInt64 = 0
    private var agentStatusGeneration: UInt64 = 0
    private var requiredBroadcastActivityRevision: UInt64 = 0

    /// Called when partner's public key is received (for persisting to settings)
    public var onPartnerKeyReceived: (@MainActor @Sendable (String, String, String) async -> Void)?

    /// Called when the partner's device name is received (for persisting to settings).
    /// Parameters are: viewerId, deviceName.
    public var onPartnerDeviceNameReceived: (@MainActor @Sendable (String, String) async -> Void)?

    /// Called when a pairing was removed by the other side.
    /// Parameter is the pairId that was unpaired.
    public var onUnpaired: (@MainActor @Sendable (String) async -> Void)?

    /// Called when a viewer connection reports that the host's subscription
    /// is no longer active.
    public var onSubscriptionRequired: (@MainActor @Sendable () async -> Void)?

    /// Provides the current pending-attention session count. Forwarded to every
    /// `ConnectedViewer` so outgoing pushes (event and silent) carry the right
    /// APNs badge value.
    public var pendingSessionCountProvider: (@MainActor @Sendable () async -> Int)?

    /// Called when any viewer submits a plugin response (iOS→Mac). The
    /// coordinator routes it to the owning plugin core's `deliverResponse`.
    public var onAgentResponseSubmission: (@MainActor @Sendable (AgentResponseSubmissionMessage) async -> Void)?

    /// Provides the current enabled-plugin presentation set, pushed to each
    /// viewer on connect. Forwarded to every `ConnectedViewer` via its
    /// `onViewerConnected` hook (spec §7.2).
    public var presentationsProvider: (@MainActor @Sendable () async -> [PluginPresentation])?

    /// Called when one viewer becomes unavailable. Other viewers remain active.
    public var onViewerUnavailable: (@MainActor @Sendable (String) async -> Void)?

    /// Called when the Relay pushes a `roomsChanged` revision update for this account.
    public var onRoomsChanged: (@MainActor @Sendable (Int) -> Void)?

    // MARK: - Computed Properties

    /// All active connections
    public var activeConnections: [ConnectedViewer] {
        Array(connections.values)
    }

    /// Whether any viewer is currently connected
    public var anyViewerConnected: Bool {
        connections.values.contains { $0.isViewerConnected }
    }

    /// Whether all viewers are connected
    public var allViewersConnected: Bool {
        guard !connections.isEmpty else { return false }
        return connections.values.allSatisfy { $0.isViewerConnected }
    }

    /// Whether any connection is in a connecting state
    public var isConnecting: Bool {
        connections.values.contains { $0.state == .connecting }
    }

    /// Combined connection state for UI display
    public var combinedState: ConnectedViewer.ConnectionState {
        if connections.isEmpty {
            return .disconnected
        }
        if connections.values.allSatisfy({ $0.state.isConnected }) {
            return .connected
        }
        if connections.values.contains(where: { $0.state == .connecting }) {
            return .connecting
        }
        if
            let reconnecting = connections.values.first(where: {
                if case .reconnecting = $0.state {
                    return true
                }
                return false
            }) {
            return reconnecting.state
        }
        if
            let error = connections.values.first(where: {
                if case .error = $0.state {
                    return true
                }
                return false
            }) {
            return error.state
        }
        return .disconnected
    }

    // MARK: - Initialization

    /// Creates a new connected viewer manager.
    ///
    /// - Parameters:
    ///   - settings: App settings containing paired viewers
    ///   - e2eeService: E2EE service for encryption
    ///   - keyPair: Stored key pair for E2EE
    public init(settings: AppSettings, e2eeService: E2EEService, keyPair: StoredKeyPair) {
        self.settings = settings
        self.e2eeService = e2eeService
        self.keyPair = keyPair
    }

    // MARK: - Connection Management

    /// Get the connection for a specific viewer
    public func connection(for viewerId: String) -> ConnectedViewer? {
        connections[viewerId]
    }

    /// Connect to all paired viewers.
    ///
    /// Creates connections for each paired viewer and establishes WebSocket connections.
    public func connectAll() async {
        guard let settings else {
            logger.error("Settings not available")
            return
        }

        logger.info("Connecting to all \(settings.pairedViewers.count) paired viewers")

        for viewer in settings.pairedViewers {
            await connect(to: viewer)
        }
    }

    /// Connect to a specific viewer.
    ///
    /// - Parameter viewer: The paired viewer to connect to
    public func connect(to viewer: PairedViewer) async {
        guard let settings else {
            logger.error("Settings not available")
            return
        }

        // Create or reuse connection
        let connection: ConnectedViewer
        if let existing = connections[viewer.id] {
            connection = existing
            logger.info("Reusing existing connection for viewer: \(viewer.displayName)")
        } else {
            // Create new E2EE service for this viewer
            guard let viewerE2EE = await createE2EEService(for: viewer) else {
                logger.error("Failed to create E2EE service for viewer: \(viewer.displayName)")
                return
            }

            connection = ConnectedViewer(pairedViewer: viewer, e2eeService: viewerE2EE)
            if let terminalRuntime, let terminalExecutor {
                connection.configureTerminalRuntime(terminalRuntime, executor: terminalExecutor, connections: terminalConnections)
            }
            if let egressGateway {
                let viewerID = viewer.id
                connection.configureEgressGateway(egressGateway) { [weak self] publicKey, publicKeyID in
                    self?.isViewerEgressAuthorized(viewerID: viewerID, publicKey: publicKey, publicKeyID: publicKeyID) ?? false
                }
            }
            connection.configureQuickPhraseSync(store: settings.quickPhrases)
            setupConnectionCallbacks(connection)
            connections[viewer.id] = connection
            logger.info("Created new connection for viewer: \(viewer.displayName)")
        }

        // Connect
        guard let serverURL = URL(string: settings.externalServerURL) else {
            logger.error("Invalid server URL: \(settings.externalServerURL)")
            return
        }

        await connection.connect(
            serverURL: serverURL,
            deviceId: settings.deviceId,
            deviceName: deviceNameClient.current(),
            username: ProcessInfo.processInfo.userName,
            publicKey: keyPair.publicKeyData.base64EncodedString(),
            publicKeyId: keyPair.keyId
        )
    }

    /// Disconnect from a specific viewer.
    ///
    /// - Parameter viewerId: The pair ID of the viewer to disconnect from
    public func disconnect(from viewerId: String) async {
        guard let connection = connections[viewerId] else {
            logger.warning("No connection found for viewer: \(viewerId)")
            return
        }

        await connection.disconnect()
        connections.removeValue(forKey: viewerId)
        logger.info("Disconnected from viewer: \(connection.viewerName)")
    }

    /// Reconnect one paired Viewer without retiring any other device's socket.
    public func reconnect(to viewerID: String) async {
        guard let viewer = settings?.pairedViewers.first(where: { $0.id == viewerID }) else { return }
        if let connection = connections[viewerID] {
            await connection.reconnect()
        } else {
            await connect(to: viewer)
        }
    }

    /// Disconnect from all viewers.
    public func disconnectAll() async {
        logger.info("Disconnecting from all viewers")

        for connection in connections.values {
            await connection.disconnect()
        }
        connections.removeAll()
    }

    /// Immediately reconnect all connections (used when system wakes from sleep).
    public func reconnectAllImmediately() async {
        logger.info("Immediate reconnection requested for all connections")

        for connection in connections.values {
            await connection.reconnectImmediately()
        }
    }

    /// Re-enable reconnection on every viewer that stopped after a terminal
    /// failure (e.g. version mismatch) and retry. Used by E2E scenarios that
    /// simulate an in-place "upgrade" of the app's reported version.
    public func enableReconnectAndRetryAll() async {
        logger.info("Enabling reconnect and retrying for all viewers")

        for connection in connections.values {
            await connection.enableReconnectAndRetry()
        }
    }

    // MARK: - Broadcasting

    /// Send a per-session state update to all connected viewers (the
    /// high-frequency path — spec §7.2). The `AgentState` carries the open form.
    public func sendAgentSessionStatusToAll(
        sessionId: String,
        pluginId: String,
        state: AgentState,
        followUpState: AgentState? = nil,
        completionTurn: PluginWorkflowTurn? = nil,
        completionID: UUID? = nil,
        conversationID: String? = nil
    ) async {
        // Enqueue synchronously on MainActor before awaiting child tasks so
        // paired updates (e.g. locally acknowledged `.doneWorking` → `.idle`)
        // cannot reorder against a subsequent `.working` event, and bump the
        // status generation so any in-flight snapshot built earlier is rebuilt
        // before sending.
        agentStatusGeneration &+= 1
        let states = followUpState.map { [state, $0] } ?? [state]
        let sends = connections.values.compactMap { connection -> Task<Void, Never>? in
            guard connection.state.isConnected else { return nil }
            return connection.enqueueAgentSessionStatuses(
                sessionId: sessionId,
                pluginId: pluginId,
                states: states,
                completionTurn: completionTurn,
                completionID: completionID,
                conversationID: conversationID
            )
        }
        await withTaskGroup(of: Void.self) { group in
            for send in sends {
                group.addTask { await send.value }
            }
        }
    }

    /// Send an encrypted push notification with arbitrary title/body to every
    /// connected viewer. Used by `notification.create --push` so a single CLI
    /// call reaches all paired iOS devices. `action` makes the notification
    /// actionable on iOS (open-form context, issue #710).
    public func sendCustomPushNotificationToAll(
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
        stableEventID: String? = nil
    ) async {
        await withTaskGroup(of: Void.self) { group in
            for connection in connections.values where connection.state.isConnected {
                group.addTask {
                    _ = await connection.sendCustomPushNotification(
                        title: title,
                        subtitle: subtitle,
                        body: body,
                        paneId: paneId,
                        action: action,
                        isQuestion: isQuestion,
                        agentID: agentID,
                        eventType: eventType,
                        orbiter: orbiter,
                        workflow: workflow,
                        schedule: schedule,
                        stableEventID: stableEventID
                    )
                }
            }
        }
    }

    package func sendWorkflowNotification(_ event: AgentWorkflowNotification, destination: String) async throws {
        let components = destination.split(separator: ":", maxSplits: 1).map(String.init)
        guard components.count == 2, let connection = connections[components[1]], connection.state.isConnected else {
            throw AgentWorkflowError("Waiting for the Host's Relay connection to this Viewer.")
        }
        let submitted: Bool
        if components[0] == "live" {
            guard connection.isViewerConnected else { throw AgentWorkflowError("Waiting for the Viewer's live connection. iOS alerts use the separate APNs channel.") }
            submitted = await connection.sendWorkflowLiveNotification(event)
        } else {
            submitted = await connection.sendCustomPushNotification(
                title: event.title, subtitle: event.subtitle, body: event.body, paneId: event.paneID,
                action: event.action, agentID: event.agentID,
                eventType: event.eventType, workflow: event.target, includeLiveNotification: false
            )
        }
        guard submitted else {
            throw AgentWorkflowError("Notification could not be submitted. Waiting for the encrypted Relay connection.")
        }
    }

    /// Send terminal stream data only to viewers subscribed to its pane.
    public func sendTerminalStream(
        _ streamMessage: TerminalStreamMessage,
        to viewerIds: Set<String>,
        leaseIDs: [String: UUID] = [:]
    ) async {
        // Admission is synchronous on the main actor. Child tasks can run in any
        // order, so they must not be responsible for enqueueing terminal bytes.
        let sends = viewerIds.compactMap { viewerId in
            connections[viewerId]?.enqueueTerminalStream(streamMessage.withLeaseId(leaseIDs[viewerId]))
        }
        await withTaskGroup(of: Void.self) { group in
            for send in sends {
                group.addTask { await send.value }
            }
        }
    }

    package func terminalSendQueueSnapshot(for viewerId: String) -> TerminalSendQueueSnapshot {
        connections[viewerId]?.terminalSendQueueSnapshot ?? .empty
    }

    /// Builds (or joins an in-flight) session state snapshot. When `minimumGeneration`,
    /// `minimumActivityRevision`, or a newer `agentStatusGeneration` exceeds the
    /// snapshot's captured values (e.g. a refresh started before an incremental
    /// completion was enqueued), discards the stale snapshot and builds a fresh one.
    private func currentSessionState(
        minimumGeneration: UInt64 = 0,
        minimumActivityRevision: UInt64 = 0
    ) async -> (snapshot: SessionStateMessage, generation: UInt64, activityRevision: UInt64, statusGeneration: UInt64) {
        func isFresh(_ result: (snapshot: SessionStateMessage, generation: UInt64, activityRevision: UInt64, statusGeneration: UInt64)) -> Bool {
            Task.isCancelled
                || (result.generation >= minimumGeneration
                    && result.activityRevision >= minimumActivityRevision
                    && result.statusGeneration >= agentStatusGeneration)
        }
        while true {
            if let existing = sessionStateBuild {
                let result = await existing.value
                if sessionStateBuild == existing {
                    sessionStateBuild = nil
                }
                if isFresh(result) {
                    return result
                }
                continue
            }
            let generation = broadcastRequestGeneration
            let revision = onWillBuildSessionState?() ?? 0
            let statusGeneration = agentStatusGeneration
            let build = Task {
                let snapshot = await onSessionStateRequest?() ?? SessionStateMessage(pairId: "", paneStates: [:])
                return (
                    snapshot: snapshot,
                    generation: generation,
                    activityRevision: revision,
                    statusGeneration: statusGeneration
                )
            }
            sessionStateBuild = build
            let result = await build.value
            if sessionStateBuild == build {
                sessionStateBuild = nil
            }
            if isFresh(result) {
                return result
            }
        }
    }

    package func requestSingleViewerSessionState() async -> SessionStateMessage {
        await currentSessionState().snapshot
    }

    public func pushSessionStateToAll() async {
        await enqueueSessionStateBroadcast().value
    }

    /// Mutations can acknowledge their commit without waiting for a full snapshot.
    @discardableResult
    package func enqueueSessionStateBroadcast() -> Task<Void, Never> {
        stateBroadcastRequested = true
        broadcastRequestGeneration &+= 1
        let currentRevision = onWillBuildSessionState?() ?? 0
        requiredBroadcastActivityRevision = max(requiredBroadcastActivityRevision, currentRevision)
        if let stateBroadcast {
            return stateBroadcast
        }
        let broadcast = Task {
            var lastBroadcastGeneration: UInt64 = 0
            var lastBroadcastRevision: UInt64 = 0
            repeat {
                stateBroadcastRequested = false
                let targetGeneration = broadcastRequestGeneration
                let targetRevision = requiredBroadcastActivityRevision
                let built = await currentSessionState(
                    minimumGeneration: targetGeneration,
                    minimumActivityRevision: targetRevision
                )
                lastBroadcastGeneration = built.generation
                lastBroadcastRevision = built.activityRevision
                // Each Viewer drains its own latest-state slot. One slow Viewer
                // must not delay the next snapshot for the other connections.
                for connection in connections.values where connection.state.isConnected && connection.isViewerConnected {
                    _ = connection.enqueueSessionState(built.snapshot)
                }
                onDidBroadcastSessionState?(built.activityRevision)
            } while stateBroadcastRequested
                || broadcastRequestGeneration > lastBroadcastGeneration
                || requiredBroadcastActivityRevision > lastBroadcastRevision
            stateBroadcast = nil
        }
        stateBroadcast = broadcast
        return broadcast
    }

    /// Send a silent badge-update push to all connected viewers. Used after
    /// `markRoomHandled` to bring the iOS badge in line with the host's new
    /// (lower) pending-attention session count.
    public func broadcastBadgeUpdate(badge: Int) async {
        await withTaskGroup(of: Void.self) { group in
            for connection in connections.values where connection.state.isConnected {
                group.addTask { await connection.sendBadgeUpdate(badge: badge) }
            }
        }
    }

    /// Push the complete enabled-plugin presentation set to all connected
    /// viewers (spec §7.2/§7.3). Used on enable/disable; per-viewer connect
    /// pushes go through each `ConnectedViewer.onViewerConnected`.
    public func pushPluginPresentationsToAll(_ presentations: [PluginPresentation]) async {
        await withTaskGroup(of: Void.self) { group in
            for connection in connections.values where connection.state.isConnected {
                group.addTask { await connection.sendPluginPresentations(presentations) }
            }
        }
    }

    // MARK: - Private Helpers

    private func createE2EEService(for viewer: PairedViewer) async -> E2EEService? {
        do {
            let viewerE2EE = E2EEService(keyPair: keyPair)

            // Establish session with this viewer's public key if available
            if
                !viewer.partnerPublicKey.isEmpty,
                let partnerKeyData = Data(base64Encoded: viewer.partnerPublicKey) {
                try await viewerE2EE.establishSession(
                    partnerPublicKey: partnerKeyData,
                    partnerKeyId: viewer.partnerPublicKeyId,
                    pairId: viewer.id
                )
                logger.info("E2EE session established for viewer: \(viewer.displayName)")
            }

            return viewerE2EE
        } catch {
            logger.error("Failed to create E2EE service for viewer \(viewer.displayName): \(error)")
            return nil
        }
    }

    private func setupConnectionCallbacks(_ connection: ConnectedViewer) {
        let viewerId = connection.id

        connection.onTerminalLayoutChanged = { [weak self] in await self?.onTerminalLayoutChanged?() }
        connection.onTerminalSelectionChanged = { [weak self] in await self?.onTerminalSelectionChanged?() }
        connection.onCommand = { [weak self] command in
            await self?.onCommand?(viewerId, command)
        }
        connection.onFileUploadFinished = { [weak self] paneID, resourceSessionID in
            self?.onFileUploadFinished?(paneID, resourceSessionID)
        }

        connection.onSessionStateRequest = { [weak self] in
            await self?.currentSessionState().snapshot ?? SessionStateMessage(
                pairId: "",
                paneStates: [:]
            )
        }

        connection.onPartnerKeyReceived = { [weak self, viewerId] publicKey, keyId in
            guard let self else { return }
            await self.onPartnerKeyReceived?(viewerId, publicKey, keyId)
        }

        connection.onPartnerDeviceNameReceived = { [weak self, viewerId] deviceName in
            guard let self else { return }
            await self.onPartnerDeviceNameReceived?(viewerId, deviceName)
        }

        connection.onStableAgentNotificationsReceived = { [weak self, viewerId] supported, publicKey, keyID in
            self?.settings?.recordStableAgentNotifications(supported, pairID: viewerId, publicKey: publicKey, keyID: keyID)
        }

        connection.onEgressClientCapabilityReceived = { [weak self, viewerId] supported, publicKey, keyID in
            self?.settings?.recordEgressClientCapability(supported, pairID: viewerId, publicKey: publicKey, keyID: keyID)
        }

        connection.onUnpaired = { [weak self, viewerId] in
            guard let self else { return }
            self.connections.removeValue(forKey: viewerId)
            await self.onUnpaired?(viewerId)
        }

        connection.onSubscriptionRequired = { [weak self] in
            await self?.onSubscriptionRequired?()
        }

        connection.onPendingSessionCount = { [weak self] in
            await self?.pendingSessionCountProvider?() ?? 0
        }

        connection.onRoomsChanged = { [weak self] revision in
            self?.onRoomsChanged?(revision)
        }

        connection.onAgentResponseSubmission = { [weak self] submission in
            await self?.onAgentResponseSubmission?(submission)
        }

        // On connect, push the current plugin presentations to just this
        // viewer (the full set). Enable/disable re-pushes go through
        // `pushPluginPresentationsToAll`.
        connection.onViewerConnected = { [weak self, weak connection] in
            guard let self, let connection else { return }
            let presentations = await self.presentationsProvider?() ?? []
            await connection.sendPluginPresentations(presentations)
        }

        connection.onViewerUnavailable = { [weak self, viewerId] in
            await self?.onViewerUnavailable?(viewerId)
        }
    }
}

extension ConnectedViewerManager: TerminalStreamSending { }

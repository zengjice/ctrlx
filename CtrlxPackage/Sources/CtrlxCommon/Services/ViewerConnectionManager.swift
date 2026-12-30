import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation

/// Manages connections to all paired hosts (when acting as a viewer).
///
/// This class coordinates multiple `ViewerConnection` instances, handling
/// connection lifecycle, event routing, and command dispatch to the correct host.
/// Used by both iOS and macOS when connecting to remote Mac hosts.
@Observable
@MainActor
final public class ViewerConnectionManager {
    // MARK: - Properties

    private let logger = Logger(label: "com.jicezeng.ctrlx.viewerconnectionmanager")

    /// Active connections keyed by pairId
    private var connections: [String: ViewerConnection] = [:]

    /// Hosts currently being connected to (guards against duplicate concurrent connect calls)
    private var connectingHosts: Set<String> = []

    /// Our stored key pair for E2EE
    private var keyPair: StoredKeyPair?

    #if os(iOS)
        /// Pending push token to send when connections are established
        private var pendingPushToken: String?
    #endif

    // MARK: - Public Callbacks

    /// Called when a per-session state update is received from any host
    public var onAgentSessionStatus: (@MainActor (AgentSessionStatusMessage) -> Void)?

    /// Called when a host pushes its plugin presentation set
    public var onPluginPresentations: ((PluginPresentationsMessage) -> Void)?

    /// Called when a host pushes a pre-baked notification over the live socket
    /// (used for Mac Viewer desktop notifications).
    public var onAgentNotification: ((AgentNotificationMessage) -> Void)?

    /// Called when session state is received from any host
    public var onSessionState: (@MainActor (SessionStateMessage) -> Void)?

    /// Called when a partner's public key is received or updated.
    ///
    /// Parameters are: hostId, publicKey (base64), keyId
    public var onPartnerKeyReceived: ((_ hostId: String, _ publicKey: String, _ keyId: String) async -> Void)?

    /// Called when a host device disconnects (but pairing is still active).
    /// Parameter is the pairId of the disconnected host.
    public var onHostDisconnected: ((_ hostId: String) async -> Void)?

    /// Called when this viewer's Relay transport is interrupted. The Host may
    /// still be running and the connection remains eligible for reconnection.
    public var onTransportInterrupted: ((_ hostId: String) async -> Void)?

    /// Called when a pairing was removed by the other side.
    /// Parameter is the pairId that was unpaired.
    public var onUnpaired: ((_ hostId: String) async -> Void)?

    /// Called when an egress tunnel frame arrives from a paired host.
    /// Parameters are: hostId (`pairId`), message, hostConnectionEpoch.
    public var onEgressTunnelMessage: (@MainActor @Sendable (_ hostId: String, _ message: EgressTunnelMessage, _ epoch: UUID) -> Void)?

    /// Called whenever a host connection's egress session resets (disconnect / reconnect / unpair).
    public var onEgressSessionReset: (@MainActor @Sendable (_ hostId: String, _ newEpoch: UUID) -> Void)?

    /// Called whenever a host publishes an updated egress authorization status.
    public var onEgressAuthorizationChanged: (@MainActor @Sendable (_ hostId: String, _ authorized: Bool) -> Void)?

    /// Called when the Relay pushes a `projectsChanged` revision update for this account.
    public var onProjectsChanged: (@MainActor @Sendable (_ hostId: String, _ revision: Int) -> Void)?

    // MARK: - Computed Properties

    /// All active connections
    public var activeConnections: [ViewerConnection] {
        Array(connections.values)
    }

    /// Every Host for which this manager owns a connection, including one that
    /// is currently reconnecting, so its workspace remains retained.
    public var managedHostIDs: [String] {
        connections.keys.sorted()
    }

    /// Whether any host is currently connected via WebSocket
    public var anyHostConnected: Bool {
        connections.values.contains { $0.isHostConnected }
    }

    /// Whether all hosts are connected
    public var allHostsConnected: Bool {
        guard !connections.isEmpty else { return false }
        return connections.values.allSatisfy { $0.isHostConnected }
    }

    /// Whether any connection is in a connecting state
    public var isConnecting: Bool {
        connections.values.contains { $0.state == .connecting }
    }

    /// E2EE service for pairing operations (not tied to any specific host).
    public var pairingService: E2EEService? {
        guard let keyPair else { return nil }
        return E2EEService(keyPair: keyPair)
    }

    // MARK: - Initialization

    /// Creates a new viewer connection manager.
    ///
    /// Resolves `SecretsService` via `@Dependency` to load or generate keys.
    /// - Throws: If key pair initialization fails
    public init() async throws {
        @Dependency(SecretsService.self) var secrets

        // Load or generate key pair
        if let existing = try secrets.loadKeyPair() {
            self.keyPair = existing
            logger.info("Loaded existing key pair for viewer mode")
        } else {
            self.keyPair = try await secrets.generateKeyPair()
            logger.info("Generated new key pair for viewer mode")
        }
    }

    // MARK: - Connection Management

    @ObservationIgnored private var quickPhraseStore: QuickPhraseStore?

    /// Configure once before connecting. Notification-only managers leave this nil.
    package func configureQuickPhraseSync(store: QuickPhraseStore) {
        quickPhraseStore = store
    }

    /// Get the connection for a specific host
    public func connection(for hostId: String) -> ViewerConnection? {
        connections[hostId]
    }

    package func registerConnectionForTesting(_ connection: ViewerConnection) {
        setupConnectionCallbacks(connection)
        connections[connection.id] = connection
    }

    /// Connect to all paired hosts.
    ///
    /// - Parameters:
    ///   - pairedHosts: List of paired hosts to connect to
    ///   - serverURL: The relay server URL
    ///   - deviceId: This device's ID
    ///   - deviceName: This device's display name
    public func connectAll(
        pairedHosts: [PairedHost],
        serverURL: URL,
        deviceId: String,
        deviceName: String
    ) async {
        logger.info("Connecting to all \(pairedHosts.count) paired hosts")

        for host in pairedHosts {
            await connect(to: host, serverURL: serverURL, deviceId: deviceId, deviceName: deviceName)
        }
    }

    /// Connect to a specific host.
    ///
    /// - Parameters:
    ///   - host: The paired host to connect to
    ///   - serverURL: The relay server URL
    ///   - deviceId: This device's ID
    ///   - deviceName: This device's display name
    public func connect(
        to host: PairedHost,
        serverURL: URL,
        deviceId: String,
        deviceName: String
    ) async {
        guard let keyPair else {
            logger.error("Cannot connect - key pair not initialized")
            return
        }

        guard !connectingHosts.contains(host.id) else {
            logger.debug("Already connecting to host: \(host.displayName)")
            return
        }
        connectingHosts.insert(host.id)
        defer { connectingHosts.remove(host.id) }

        // Create or reuse connection
        let connection: ViewerConnection
        if let existing = connections[host.id] {
            connection = existing
            logger.info("Reusing existing connection for host: \(host.displayName)")
        } else {
            guard let e2eeService = await createE2EEService(for: host) else {
                logger.error("Failed to create E2EE service for host: \(host.displayName)")
                return
            }

            connection = ViewerConnection(pairedDevice: host, e2eeService: e2eeService)
            if let quickPhraseStore {
                connection.relayClient.configureQuickPhraseSync(store: quickPhraseStore, pairID: host.id)
            }
            setupConnectionCallbacks(connection)
            connections[host.id] = connection
            logger.info("Created new connection for host: \(host.displayName)")
        }

        await connection.connect(
            serverURL: serverURL,
            deviceId: deviceId,
            deviceName: deviceName,
            publicKey: keyPair.publicKeyData.base64EncodedString(),
            publicKeyId: keyPair.keyId
        )

        #if os(iOS)
            // Send pending push token if we have one
            if let token = pendingPushToken {
                await connection.sendPushToken(token)
            }
        #endif
    }

    /// Disconnect from a specific host.
    ///
    /// - Parameter hostId: The pair ID of the host to disconnect from
    public func disconnect(from hostId: String) async {
        guard let connection = connections[hostId] else {
            logger.warning("No connection found for host: \(hostId)")
            return
        }

        await connection.disconnect()
        connections.removeValue(forKey: hostId)
        logger.info("Disconnected from host: \(connection.hostName)")
    }

    /// Replace just the selected Host connection, or connect it if absent.
    public func reconnect(to host: PairedHost, serverURL: URL, deviceId: String, deviceName: String) async {
        if let connection = connections[host.id] {
            await connection.reconnect()
        } else {
            await connect(to: host, serverURL: serverURL, deviceId: deviceId, deviceName: deviceName)
        }
    }

    /// Refresh online Hosts and attempt recovery for every offline paired Host.
    public func refresh(pairedHosts: [PairedHost], serverURL: URL, deviceId: String, deviceName: String) async {
        await withTaskGroup(of: Void.self) { group in
            for host in pairedHosts {
                group.addTask {
                    await self.refreshHost(host, serverURL: serverURL, deviceId: deviceId, deviceName: deviceName)
                }
            }
        }
    }

    private func refreshHost(_ host: PairedHost, serverURL: URL, deviceId: String, deviceName: String) async {
        if let connection = connections[host.id] {
            if connection.isHostConnected {
                await connection.probeConnectionLiveness()
                await connection.requestSessionState()
            } else {
                await connection.reconnectImmediately()
            }
        } else {
            await connect(to: host, serverURL: serverURL, deviceId: deviceId, deviceName: deviceName)
        }
    }

    /// Disconnect from all hosts.
    public func disconnectAll() async {
        logger.info("Disconnecting from all hosts")

        for connection in connections.values {
            await connection.disconnect()
        }
        connections.removeAll()
    }

    /// Immediately reconnect all connections (used when app becomes active).
    public func reconnectAllImmediately() async {
        logger.info("Immediate reconnection requested for all connections")

        await withTaskGroup(of: Void.self) { group in
            for connection in connections.values {
                group.addTask {
                    await connection.reconnectImmediately()
                }
            }
        }
    }

    /// Re-enable reconnection on every connection that stopped after a terminal
    /// failure (e.g. version mismatch) and retry. Used by E2E scenarios that
    /// simulate an in-place "upgrade" of the app's reported version.
    public func enableReconnectAndRetryAll() async {
        logger.info("Enabling reconnect and retrying for all connections")

        for connection in connections.values {
            await connection.enableReconnectAndRetry()
        }
    }

    // MARK: - Commands

    /// Send a command to a specific host.
    ///
    /// - Parameters:
    ///   - command: The command specification
    ///   - paneId: The tmux pane ID to target
    ///   - hostId: The pair ID of the host to send to
    ///   - timeout: Maximum time to wait for response
    /// - Returns: Result containing the response or error
    public func sendCommand<C: CommandSpec>(
        _ command: C,
        paneId: String,
        hostId: String,
        timeout: TimeInterval = 15,
        inputBinding: ViewerWorkspaceInputBinding? = nil
    ) async -> Result<C.Response, Error> {
        guard let connection = connections[hostId] else {
            return .failure(ViewerRelayClientError.notConnected)
        }
        return await connection.sendCommand(command, paneId: paneId, timeout: timeout, inputBinding: inputBinding)
    }

    /// Request session state from all connected hosts.
    public func requestAllSessionStates() async {
        await withTaskGroup(of: Void.self) { group in
            for connection in connections.values where connection.isHostConnected {
                group.addTask {
                    await connection.requestSessionState()
                }
            }
        }
    }

    /// Request session state from a specific host.
    public func requestSessionState(for hostId: String) async {
        guard let connection = connections[hostId], connection.isHostConnected else {
            logger.debug("Cannot request session state - host not connected: \(hostId)")
            return
        }

        await connection.requestSessionState()
    }

    // MARK: - Push Notifications

    #if os(iOS)
        /// Send push notification token to all connected hosts.
        ///
        /// - Parameter token: The APNs device token as a hex string
        public func sendPushTokenToAll(_ token: String) async {
            pendingPushToken = token

            for connection in connections.values {
                guard !Task.isCancelled else { return }
                await connection.sendPushToken(token)
            }
        }
    #endif

    // MARK: - Private Helpers

    private func createE2EEService(for host: PairedHost) async -> E2EEService? {
        guard let keyPair else {
            logger.error("Key pair not available for E2EE service creation")
            return nil
        }

        do {
            let e2eeService = E2EEService(keyPair: keyPair)

            // Establish session with this host's public key if available
            if
                !host.partnerPublicKey.isEmpty,
                let partnerKeyData = Data(base64Encoded: host.partnerPublicKey) {
                try await e2eeService.establishSession(
                    partnerPublicKey: partnerKeyData,
                    partnerKeyId: host.partnerPublicKeyId,
                    pairId: host.id
                )
                logger.info("E2EE session established for host: \(host.displayName)")
            }

            return e2eeService
        } catch {
            logger.error("Failed to create E2EE service for host \(host.displayName): \(error)")
            return nil
        }
    }

    func setupConnectionCallbacks(_ connection: ViewerConnection) {
        let hostId = connection.id

        connection.setupCallbacks(
            onAgentSessionStatus: { [weak self] status in
                // Keep incremental status updates strictly ordered against
                // full `sessionState` snapshots on the main actor.
                self?.onAgentSessionStatus?(status)
            },
            onPluginPresentations: { [weak self] presentations in
                Task { @MainActor [weak self] in
                    self?.onPluginPresentations?(presentations)
                }
            },
            onAgentNotification: { [weak self] notification in
                Task { @MainActor [weak self] in
                    self?.onAgentNotification?(notification)
                }
            },
            onSessionState: { [weak self] state in
                // Remap workspace ownership in the same main-actor turn that
                // publishes the new Files catalog, before SwiftUI observes it.
                self?.onSessionState?(state)
            },
            onPartnerKeyReceived: { [weak self] publicKey, keyId in
                guard let self else { return }
                await self.onPartnerKeyReceived?(hostId, publicKey, keyId)
            },
            onTransportInterrupted: { [weak self] in
                guard let self else { return }
                await self.onTransportInterrupted?(hostId)
            },
            onHostDisconnected: { [weak self] in
                guard let self else { return }
                await self.onHostDisconnected?(hostId)
            },
            onUnpaired: { [weak self] in
                guard let self else { return }
                self.connections.removeValue(forKey: hostId)
                await self.onUnpaired?(hostId)
            }
        )
        connection.relayClient.onEgressTunnelMessage = { [weak self] message, epoch in
            self?.onEgressTunnelMessage?(hostId, message, epoch)
        }
        connection.relayClient.onEgressSessionReset = { [weak self] newEpoch in
            self?.onEgressSessionReset?(hostId, newEpoch)
        }
        connection.relayClient.onEgressAuthorizationChanged = { [weak self] authorized in
            self?.onEgressAuthorizationChanged?(hostId, authorized)
        }
        connection.relayClient.onProjectsChanged = { [weak self] revision in
            self?.onProjectsChanged?(hostId, revision)
        }
    }
}

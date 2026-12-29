import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Logging
import Security

/// Persisted per-remote-Host local egress proxy configuration on Host B.
public struct LocalEgressProxyConfig: Codable, Sendable, Equatable, Hashable {
    public var enabled: Bool
    public var port: UInt16

    public init(enabled: Bool = false, port: UInt16) {
        self.enabled = enabled
        self.port = port
    }
}

/// Observable runtime state for one remote Host's local egress proxy listener.
public struct LocalEgressProxyStatus: Sendable, Equatable {
    public var isListening = false
    public var boundPort: UInt16?
    public var lastError: String?
    public var isRemoteConnected = false
    public var hostSupportsGateway = false
    public var hostAuthorized = false
    public var activeStreams = 0

    public init() { }
}

/// Manages one `LocalEgressProxy` listener per enabled paired remote Host on Host B.
///
/// Stores per-host random credentials strictly in `SecretsService` (Keychain) and
/// notifies `HostEgressGateway` whenever active local listening ports change so
/// Host A's self-loop detector stays synchronized on the same Mac.
@Observable
@MainActor
final public class LocalEgressProxyManager {
    private let logger = Logger(label: "com.jicezeng.ctrlx.egress.localmanager")

    @ObservationIgnored
    @Dependency(SecretsService.self) private var secrets

    public private(set) var statuses: [String: LocalEgressProxyStatus] = [:]

    @ObservationIgnored private var proxies: [String: LocalEgressProxy] = [:]
    @ObservationIgnored private var activePortsByHost: [String: UInt16] = [:]
    @ObservationIgnored private var activeInboundChannels: [String: (epoch: UUID, channel: EgressInboundChannel<EgressTunnelMessage>)] = [:]
    @ObservationIgnored private var protocolFailedEpochs: [String: UUID] = [:]
    @ObservationIgnored private var serialSyncTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var streamIDSequences: [String: EgressStreamIDSequence] = [:]
    @ObservationIgnored private var lifecycleTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lifecycleGenerations: [String: UInt64] = [:]
    @ObservationIgnored private weak var settings: AppSettings?
    @ObservationIgnored private weak var viewerConnectionManager: ViewerConnectionManager?
    @ObservationIgnored private var onActivePortsChanged: (@MainActor @Sendable (Set<UInt16>) -> Void)?

    public var activeLocalPorts: Set<UInt16> {
        Set(activePortsByHost.values)
    }

    public init() { }

    public func configure(
        settings: AppSettings,
        viewerConnectionManager: ViewerConnectionManager?,
        onActivePortsChanged: @escaping @MainActor @Sendable (Set<UInt16>) -> Void
    ) {
        self.settings = settings
        self.viewerConnectionManager = viewerConnectionManager
        self.onActivePortsChanged = onActivePortsChanged
    }

    public func status(for hostID: String) -> LocalEgressProxyStatus {
        statuses[hostID] ?? LocalEgressProxyStatus()
    }

    /// Live actor diagnostics for an active local proxy listener (if running).
    public func proxyDiagnostics(for hostID: String) async -> LocalEgressProxy.Diagnostics? {
        guard let proxy = proxies[hostID] else { return nil }
        return await proxy.diagnostics()
    }

    /// Reconciles all configured local proxies against `settings.localEgressProxyConfigs`.
    public func reconcileAll() async {
        guard let settings else { return }
        let knownHostIDs = Set(settings.pairedHosts.map(\.id))

        // Stop proxies for removed or disabled hosts (including any with in-flight startup tasks).
        let trackedHostIDs = Set(proxies.keys)
            .union(lifecycleTasks.keys)
            .union(activePortsByHost.keys)
        for hostID in trackedHostIDs {
            let config = settings.localEgressProxyConfig(for: hostID)
            if !knownHostIDs.contains(hostID) || config?.enabled != true {
                await stopProxy(for: hostID)
            }
        }

        // Start or restart enabled proxies.
        for host in settings.pairedHosts {
            guard let config = settings.localEgressProxyConfig(for: host.id), config.enabled else {
                updateConnectionStatusProjection(for: host.id)
                continue
            }
            await ensureRunning(hostID: host.id, port: config.port)
        }
    }

    /// Starts or restarts the local proxy listener for `hostID` on `port`.
    /// Serialized per host and fenced by `lifecycleGenerations` so a disable/unpair
    /// during Keychain lookup or `NWListener.start` can never resurrect a listener (Review #7).
    public func ensureRunning(hostID: String, port: UInt16) async {
        await runLifecycle(for: hostID) { [weak self] generation in
            await self?.performEnsureRunning(hostID: hostID, port: port, generation: generation)
        }
    }

    private func performEnsureRunning(hostID: String, port: UInt16, generation: UInt64) async {
        guard let settings else { return }
        guard
            isLifecycleCurrent(hostID: hostID, generation: generation),
            settings.getHostPairing(id: hostID) != nil,
            let config = settings.localEgressProxyConfig(for: hostID),
            config.enabled,
            config.port == port
        else { return }

        // Keep an already-running healthy listener intact on its bound port even if
        // a newly-configured second host collides with it (Review #9).
        if let existing = proxies[hostID], activePortsByHost[hostID] == port {
            await existing.updateSelfRelayHosts(currentSelfRelayHosts())
            await syncRemoteSession(for: hostID)
            return
        }

        // Reject port conflict if another host already holds or claims this port.
        if
            let liveOwner = activePortsByHost.first(where: { $0.key != hostID && $0.value == port })?.key
            ?? settings.conflictingLocalEgressHostID(forPort: port, excluding: hostID) {
            let conflictName = settings.getHostPairing(id: liveOwner)?.displayName ?? liveOwner
            await performStopProxy(for: hostID)
            var current = status(for: hostID)
            current.isListening = false
            current.boundPort = nil
            current.lastError = "Port \(port) is already assigned to \(conflictName)."
            statuses[hostID] = current
            return
        }

        await performStopProxy(for: hostID)

        do {
            let password = try await ensurePassword(for: hostID)
            guard
                isLifecycleCurrent(hostID: hostID, generation: generation),
                settings.getHostPairing(id: hostID) != nil,
                let latestConfig = settings.localEgressProxyConfig(for: hostID),
                latestConfig.enabled,
                latestConfig.port == port
            else { return }

            let sequence = streamIDSequence(for: hostID)
            let proxy = LocalEgressProxy(
                hostID: hostID,
                port: port,
                username: EgressLimits.localProxyUsername,
                password: password,
                selfRelayHosts: currentSelfRelayHosts(),
                streamIDSequence: sequence
            )
            let bound = try await proxy.start()

            // Re-verify after awaiting NWListener bind: if disabled/unpaired/superseded
            // while binding, immediately stop the brand-new listener and do not register it.
            guard
                isLifecycleCurrent(hostID: hostID, generation: generation),
                settings.getHostPairing(id: hostID) != nil,
                let postBindConfig = settings.localEgressProxyConfig(for: hostID),
                postBindConfig.enabled,
                postBindConfig.port == port
            else {
                await proxy.stop()
                return
            }

            proxies[hostID] = proxy
            activePortsByHost[hostID] = bound
            var current = status(for: hostID)
            current.isListening = true
            current.boundPort = bound
            current.lastError = nil
            statuses[hostID] = current
            onActivePortsChanged?(activeLocalPorts)
            await syncRemoteSession(for: hostID)
            logger.info("Started local egress proxy for host \(hostID) on 127.0.0.1:\(bound)")
        } catch {
            guard isLifecycleCurrent(hostID: hostID, generation: generation) else { return }
            var current = status(for: hostID)
            current.isListening = false
            current.boundPort = nil
            current.lastError = error.localizedDescription
            statuses[hostID] = current
            logger.error("Failed to start local egress proxy for host \(hostID): \(error.localizedDescription)")
        }
    }

    public func stopProxy(for hostID: String) async {
        await runLifecycle(for: hostID) { [weak self] _ in
            await self?.performStopProxy(for: hostID)
        }
    }

    private func performStopProxy(for hostID: String) async {
        activeInboundChannels.removeValue(forKey: hostID)
        protocolFailedEpochs.removeValue(forKey: hostID)
        serialSyncTasks.removeValue(forKey: hostID)?.task.cancel()
        if let proxy = proxies.removeValue(forKey: hostID) {
            await proxy.stop()
        }
        let hadPort = activePortsByHost.removeValue(forKey: hostID) != nil
        if var current = statuses[hostID] {
            current.isListening = false
            current.boundPort = nil
            current.activeStreams = 0
            statuses[hostID] = current
        }
        if hadPort {
            onActivePortsChanged?(activeLocalPorts)
        }
    }

    public func stopAll() async {
        let allHostIDs = Set(proxies.keys).union(lifecycleTasks.keys).union(activePortsByHost.keys)
        for hostID in allHostIDs {
            await stopProxy(for: hostID)
        }
    }

    /// Cleans up listener, status, stream sequence, and Keychain token when a remote Host is unpaired.
    public func handleHostUnpaired(_ hostID: String) async {
        await runLifecycle(for: hostID) { [weak self] _ in
            guard let self else { return }
            await self.performStopProxy(for: hostID)
            self.statuses.removeValue(forKey: hostID)
            self.streamIDSequences.removeValue(forKey: hostID)
            try? await self.secrets.deleteSecret(Self.keychainAccount(for: hostID))
        }
    }

    private func runLifecycle(
        for hostID: String,
        operation: @escaping @MainActor (UInt64) async -> Void
    ) async {
        let generation = (lifecycleGenerations[hostID] ?? 0) &+ 1
        lifecycleGenerations[hostID] = generation
        let previous = lifecycleTasks[hostID]
        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            await operation(generation)
            if self?.lifecycleGenerations[hostID] == generation {
                self?.lifecycleTasks.removeValue(forKey: hostID)
            }
        }
        lifecycleTasks[hostID] = task
        await task.value
    }

    private func isLifecycleCurrent(hostID: String, generation: UInt64) -> Bool {
        lifecycleGenerations[hostID] == generation
    }

    private func streamIDSequence(for hostID: String) -> EgressStreamIDSequence {
        if let existing = streamIDSequences[hostID] {
            return existing
        }
        let created = EgressStreamIDSequence()
        streamIDSequences[hostID] = created
        return created
    }

    /// Propagates updated Relay server hostname into all active proxies' anti-loop guards.
    public func updateRelayServerURL(_ serverURL: String) async {
        let hosts = EgressDomainValidator.hostFromURLString(serverURL).map { Set([$0]) } ?? []
        for proxy in proxies.values {
            await proxy.updateSelfRelayHosts(hosts)
        }
    }

    /// Called by `ViewerConnectionManager.onEgressTunnelMessage`.
    /// Delivers frames strictly in FIFO order via the cached bounded channel on the hot path,
    /// falling back to a per-host serialized task only when attaching a brand-new epoch.
    public func handleInboundTunnelMessage(hostID: String, message: EgressTunnelMessage, epoch: UUID) {
        updateConnectionStatusProjection(for: hostID)
        guard protocolFailedEpochs[hostID] != epoch else { return }
        guard let proxy = proxies[hostID] else { return }
        if serialSyncTasks[hostID] == nil, let cached = activeInboundChannels[hostID], cached.epoch == epoch {
            if !cached.channel.enqueue(message) {
                logger.warning("Viewer egress inbound queue overflow for host \(hostID); failing closed on epoch")
                protocolFailedEpochs[hostID] = epoch
                activeInboundChannels.removeValue(forKey: hostID)
                enqueueSerialized(for: hostID) { [weak self] in
                    await self?.resetProxyForProtocolError(hostID: hostID, expectedEpoch: epoch)
                }
            }
            return
        }
        enqueueSerialized(for: hostID) { [weak self] in
            guard let self else { return }
            guard self.protocolFailedEpochs[hostID] != epoch else { return }
            await self.syncRemoteSession(for: hostID)
            await proxy.enqueueRemoteInbound(epoch: epoch, message: message)
        }
    }

    /// Called by `ViewerConnectionManager.onEgressSessionReset`.
    public func handleRemoteSessionReset(hostID: String, newEpoch: UUID) {
        protocolFailedEpochs.removeValue(forKey: hostID)
        streamIDSequences[hostID]?.clearOtherEpochs(keeping: newEpoch)
        updateConnectionStatusProjection(for: hostID)
        activeInboundChannels.removeValue(forKey: hostID)
        enqueueSerialized(for: hostID) { [weak self] in
            await self?.resetProxySession(hostID: hostID, newEpoch: newEpoch)
        }
    }

    /// Called by `ViewerConnectionManager.onEgressAuthorizationChanged`.
    public func handleAuthorizationChanged(hostID: String, authorized: Bool) {
        updateConnectionStatusProjection(for: hostID)
        enqueueSerialized(for: hostID) { [weak self] in
            await self?.syncRemoteSession(for: hostID)
        }
    }

    public func syncRemoteSession(for hostID: String) async {
        updateConnectionStatusProjection(for: hostID)
        guard let proxy = proxies[hostID] else {
            activeInboundChannels.removeValue(forKey: hostID)
            return
        }
        guard
            let connection = viewerConnectionManager?.connection(for: hostID),
            connection.relayClient.canUseEgressTunnelTransport
        else {
            activeInboundChannels.removeValue(forKey: hostID)
            await proxy.resetRemoteSession()
            return
        }
        let client = connection.relayClient
        let epoch = client.currentHostConnectionEpoch
        let authorized = client.hostEgressAuthorized
        let maxChunk = client.egressMaxChunkBytes
        let channel = await proxy.attachRemoteSession(
            epoch: epoch,
            authorized: authorized,
            maxChunkBytes: maxChunk,
            isEpochCurrent: { [weak client] expectedEpoch in
                await MainActor.run {
                    guard let client else { return false }
                    return client.canUseEgressTunnelTransport && client.currentHostConnectionEpoch == expectedEpoch
                }
            },
            send: { [weak client] message, expectedEpoch in
                guard let client else { return false }
                return await client.sendEgressTunnel(message, expectedHostConnectionEpoch: expectedEpoch)
            }
        )
        activeInboundChannels[hostID] = (epoch: epoch, channel: channel)
    }

    private func resetProxySession(hostID: String, newEpoch: UUID) async {
        activeInboundChannels.removeValue(forKey: hostID)
        guard let proxy = proxies[hostID] else { return }
        await proxy.resetRemoteSession(newEpoch: newEpoch)
    }

    private func resetProxyForProtocolError(hostID: String, expectedEpoch: UUID) async {
        activeInboundChannels.removeValue(forKey: hostID)
        guard let proxy = proxies[hostID] else { return }
        await proxy.resetForProtocolError(expectedEpoch: expectedEpoch)
        updateConnectionStatusProjection(for: hostID)
    }

    private func enqueueSerialized(for hostID: String, operation: @escaping @MainActor () async -> Void) {
        let previous = serialSyncTasks[hostID]?.task
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard !Task.isCancelled else { return }
            await operation()
            if self?.serialSyncTasks[hostID]?.token == token {
                self?.serialSyncTasks.removeValue(forKey: hostID)
            }
        }
        serialSyncTasks[hostID] = (token: token, task: task)
    }

    // MARK: - Credentials & Surge Config Generation

    public static func keychainAccount(for hostID: String) -> String {
        "egress-proxy.\(hostID)"
    }

    public func ensurePassword(for hostID: String) async throws -> String {
        let account = Self.keychainAccount(for: hostID)
        if let existing = try await secrets.loadSecret(account), !existing.isEmpty {
            return existing
        }
        let generated = try Self.generateRandomPassword()
        try await secrets.storeSecret(generated, account)
        return generated
    }

    public func regeneratePassword(for hostID: String) async throws -> String {
        let account = Self.keychainAccount(for: hostID)
        let generated = try Self.generateRandomPassword()
        try await secrets.storeSecret(generated, account)
        await runLifecycle(for: hostID) { [weak self] generation in
            guard let self else { return }
            await self.performStopProxy(for: hostID)
            if let config = self.settings?.localEgressProxyConfig(for: hostID), config.enabled {
                await self.performEnsureRunning(hostID: hostID, port: config.port, generation: generation)
            }
        }
        return generated
    }

    public enum SurgeNodeProtocol: String, CaseIterable, Sendable, Identifiable {
        case http
        case socks5

        public var id: String {
            rawValue
        }

        public var displayName: String {
            switch self {
            case .http: "HTTP"
            case .socks5: "SOCKS5"
            }
        }
    }

    /// Returns a collision-safe Surge node name for `host`.
    /// Uses `CtrlX-<SanitizedName>` when unique and appends `-\(port)` when another
    /// paired Host sanitizes to the same base name (Review #14).
    public func surgeNodeName(for host: PairedHost, port: UInt16) -> String {
        let base = Self.sanitizedSurgeNodeName(host.displayName)
        let hasCollision = settings?.pairedHosts.contains { other in
            other.id != host.id && Self.sanitizedSurgeNodeName(other.displayName) == base
        } ?? false
        return hasCollision ? "\(base)-\(port)" : base
    }

    /// Generates a ready-to-paste Surge `[Proxy]` line for `host`.
    public func surgeProxyLine(
        for host: PairedHost,
        port: UInt16,
        protocol proto: SurgeNodeProtocol
    ) async throws -> String {
        let password = try await ensurePassword(for: host.id)
        let nodeName = surgeNodeName(for: host, port: port)
        return "\(nodeName) = \(proto.rawValue), 127.0.0.1, \(port), \(EgressLimits.localProxyUsername), \(password), test-url=\(EgressLimits.defaultSurgeTestURL)"
    }

    /// Recommended Surge `[Rule]` lines preventing CtrlX Relay loops and Google/OpenAI QUIC leaks.
    public func surgeRecommendedRulesSnippet(nodeName: String, relayServerURL: String) -> String {
        var lines: [String] = [
            "PROCESS-NAME,CtrlX,DIRECT",
        ]
        if let relayHost = EgressDomainValidator.hostFromURLString(relayServerURL) {
            lines.append("DOMAIN,\(relayHost),DIRECT")
        }
        lines.append("AND,((PROTOCOL,UDP),(DEST-PORT,443),(OR,((DOMAIN-SUFFIX,googleapis.com),(DOMAIN-SUFFIX,openai.com),(DOMAIN-SUFFIX,chatgpt.com)))),REJECT-NO-DROP")
        lines.append("DOMAIN-SUFFIX,chatgpt.com,\(nodeName)")
        lines.append("DOMAIN-SUFFIX,openai.com,\(nodeName)")
        lines.append("DOMAIN-SUFFIX,googleapis.com,\(nodeName)")
        lines.append("DOMAIN-SUFFIX,anthropic.com,\(nodeName)")
        return lines.joined(separator: "\n")
    }

    public static func sanitizedSurgeNodeName(_ displayName: String) -> String {
        let allowed = displayName.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" {
                return Character(scalar)
            }
            return "-"
        }
        let collapsed = String(allowed)
            .split(separator: "-")
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        let suffix = collapsed.isEmpty ? "Host" : String(collapsed.prefix(24))
        return "CtrlX-\(suffix)"
    }

    public static func generateRandomPassword() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw EgressConnectionError.failed("Could not generate random proxy password (OSStatus \(status)).")
        }
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - Private

    private func currentSelfRelayHosts() -> Set<String> {
        guard let url = settings?.externalServerURL, let host = EgressDomainValidator.hostFromURLString(url) else {
            return []
        }
        return [host]
    }

    private func updateConnectionStatusProjection(for hostID: String) {
        var current = statuses[hostID] ?? LocalEgressProxyStatus()
        if let connection = viewerConnectionManager?.connection(for: hostID) {
            let epochFailed = protocolFailedEpochs[hostID] == connection.relayClient.currentHostConnectionEpoch
            current.isRemoteConnected = connection.isHostConnected
            current.hostSupportsGateway = connection.relayClient.hostSupportsEgressGateway
            current.hostAuthorized = connection.relayClient.hostEgressAuthorized && !epochFailed
        } else {
            current.isRemoteConnected = false
            current.hostSupportsGateway = false
            current.hostAuthorized = false
        }
        statuses[hostID] = current
    }
}

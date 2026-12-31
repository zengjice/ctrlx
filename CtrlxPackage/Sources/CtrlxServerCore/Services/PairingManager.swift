import CryptoKit
import CtrlxCore
import CtrlxEncryption
import Dependencies
import Foundation
import Logging

/// Manages device pairing between the host app and viewers via the external server.
///
/// Handles pairing code generation, registration, and the overall pairing flow.
/// Supports pairing with multiple viewers.
@Observable
@MainActor
final public class PairingManager {
    // MARK: - Pairing State

    /// Current state of the pairing process (for the active pairing operation)
    public enum State: Equatable, Sendable {
        case idle
        case generatingCode
        case waitingForPairing(code: String, expiresAt: Date)
        case error(String)

        public var isWaiting: Bool {
            if case .waitingForPairing = self {
                return true
            }
            return false
        }
    }

    // MARK: - Properties

    private let logger = Logger(label: "com.jicezeng.ctrlx.pairing")

    /// Current pairing state (for adding new devices)
    public private(set) var state: State = .idle

    /// The app settings for storing pairing data
    private weak var settings: AppSettings?

    /// E2EE service for encryption key management
    private let e2eeService: E2EEService

    /// Task for polling pairing completion
    private var pollingTask: Task<Void, Never>?

    public struct PendingReviewInvitation: Codable, Equatable, Sendable {
        package let pairID: String
        package let serverURL: String
        package let hostDeviceID: String
        package let publicKeyID: String
        package let expiresAt: Date
    }

    public private(set) var pendingReviewInvitation: PendingReviewInvitation?
    public private(set) var reviewInvitationToken: String?
    public private(set) var isCreatingReviewInvitation = false
    public private(set) var isRevokingReviewInvitation = false
    public private(set) var reviewInvitationError: String?
    private var reviewPollingTask: Task<Void, Never>?
    private var reviewPollingGeneration = 0
    private static let reviewInvitationKey = "pendingReviewPairingInvitation"

    @ObservationIgnored
    @Dependency(PreferencesService.self) private var preferences

    /// Code expiry duration in seconds (matches server)
    private let codeExpirySeconds: TimeInterval = 300

    /// Error shown when the relay rejects a registration with
    /// `SUBSCRIPTION_REQUIRED`; `retryAfterSubscriptionRestored()` keys off it.
    package static let subscriptionRequiredErrorMessage = "Subscription required — open Settings → Relay → Relay Authorization"

    /// Callback when a new viewer is successfully paired
    public var onViewerPaired: ((PairedViewer) -> Void)?

    /// Callback invoked whenever one or more viewers are unpaired locally (UI, CLI, or E2E)
    /// so active connections and `HostEgressGateway` sessions tear down immediately (Review #1).
    public var onViewersUnpaired: (@MainActor @Sendable ([String]) async -> Void)?

    /// This Mac's advertised device name (overridable in E2E for deterministic screenshots).
    @ObservationIgnored
    @Dependency(DeviceNameClient.self) private var deviceNameClient

    /// Relay pairing endpoints (injectable so tests never touch the network).
    @ObservationIgnored
    @Dependency(PairingAPIClient.self) private var apiClient

    // MARK: - Initialization

    public init(settings: AppSettings, e2eeService: E2EEService) {
        self.settings = settings
        self.e2eeService = e2eeService
        if let data = preferences.data(Self.reviewInvitationKey) {
            do {
                self.pendingReviewInvitation = try JSONDecoder().decode(PendingReviewInvitation.self, from: data)
            } catch {
                self.reviewInvitationError = "The saved review invitation could not be read."
                logger.error("Could not decode the saved review invitation")
            }
        }
    }

    // MARK: - Public Properties

    /// Our public key info for E2EE
    public var publicKeyInfo: PublicKeyInfo {
        e2eeService.publicKeyInfo
    }

    /// All paired viewers (convenience accessor)
    public var pairedViewers: [PairedViewer] {
        settings?.pairedViewers ?? []
    }

    /// Whether at least one viewer is paired
    public var hasPairedViewers: Bool {
        settings?.isPaired ?? false
    }

    // MARK: - Pairing Flow

    public func createReviewInvitation() async {
        guard let settings, pendingReviewInvitation == nil, !isCreatingReviewInvitation else { return }
        let serverURL = settings.externalServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        isCreatingReviewInvitation = true
        reviewInvitationError = nil
        defer { isCreatingReviewInvitation = false }

        let token = SymmetricKey(size: .bits256).withUnsafeBytes { bytes in
            bytes.map { String(format: "%02X", $0) }.joined()
        }
        let registration = PairingRegistration(
            deviceId: settings.deviceId, deviceName: deviceNameClient.current(), pairingCode: token,
            publicKey: e2eeService.publicKey.base64EncodedString(), publicKeyId: e2eeService.keyId,
            username: ProcessInfo.processInfo.userName
        )
        do {
            _ = try RelayCredentials.storageKey(server: serverURL, pairID: nil, role: nil)
            try RelayCredentials.requireSecureTransport(serverURL)
            let response = try await apiClient.registerReviewInvitation(serverURL, registration)
            switch response {
            case let .registered(info):
                guard
                    let expiresAt = info.expiresAt, expiresAt > .now,
                    expiresAt.timeIntervalSinceNow <= ReviewInvitation.lifetime + 60,
                    info.relayCredential != nil
                else { throw PairingError.reviewInvitationUnsupported }
                let pending = PendingReviewInvitation(
                    pairID: info.pairId, serverURL: serverURL,
                    hostDeviceID: registration.deviceId,
                    publicKeyID: registration.publicKeyId, expiresAt: expiresAt
                )
                try preferences.setData(JSONEncoder().encode(pending), Self.reviewInvitationKey)
                pendingReviewInvitation = pending
                reviewInvitationToken = token
                resumeReviewInvitation()
            case let .error(error):
                reviewInvitationError = error.message
            case .paired:
                throw PairingError.invalidResponse
            }
        } catch {
            reviewInvitationError = error.localizedDescription
        }
    }

    public func resumeReviewInvitation() {
        guard let pending = pendingReviewInvitation else { return }
        stopReviewInvitationPolling()
        reviewPollingGeneration += 1
        let generation = reviewPollingGeneration
        reviewPollingTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == reviewPollingGeneration {
                    reviewPollingTask = nil
                }
            }
            while !Task.isCancelled, pendingReviewInvitation == pending {
                if await refreshReviewInvitation() {
                    break
                }
                do { try await Task.sleep(for: .seconds(15)) }
                catch { break }
            }
        }
    }

    /// Returns true when polling should stop. The record never contains the bearer token.
    package func refreshReviewInvitation() async -> Bool {
        guard !Task.isCancelled, let pending = pendingReviewInvitation, let settings, !isRevokingReviewInvitation else { return true }
        guard matchesReviewHost(pending, settings: settings)
        else {
            reviewInvitationError = "Restore this invitation's Relay and encryption identity, or revoke it."
            return true
        }
        do {
            let status = try await apiClient.status(pending.serverURL, pending.pairID)
            guard
                !Task.isCancelled, !isRevokingReviewInvitation, pendingReviewInvitation == pending,
                matchesReviewHost(pending, settings: settings)
            else { return true }
            if status.pairingCompleted == true || status.viewerConnected {
                let viewer = PairedViewer(
                    id: pending.pairID, deviceName: status.viewerDeviceName ?? "Reviewer",
                    partnerPublicKey: "", partnerPublicKeyId: "", pairedAt: .now,
                    pairingOrigin: .reviewInvitation
                )
                settings.addPairing(viewer)
                clearReviewInvitation()
                onViewerPaired?(viewer)
                return true
            }
        } catch {
            guard !Task.isCancelled, pendingReviewInvitation == pending else { return true }
            reviewInvitationError = "Could not confirm review pairing: \(error.localizedDescription)"
        }
        if pending.expiresAt <= .now {
            reviewInvitationError = "This invitation has expired. Revoke it before creating another."
            return true
        }
        return false
    }

    public func revokeReviewInvitation() async {
        guard let pending = pendingReviewInvitation, !isRevokingReviewInvitation else { return }
        isRevokingReviewInvitation = true
        stopReviewInvitationPolling()
        do {
            try await apiClient.revokeReviewInvitation(pending.serverURL, pending.pairID)
            if pendingReviewInvitation == pending {
                clearReviewInvitation()
            }
        } catch {
            reviewInvitationError = "Could not revoke the invitation: \(error.localizedDescription)"
        }
        isRevokingReviewInvitation = false
        if pendingReviewInvitation != nil {
            resumeReviewInvitation()
        }
    }

    package func stopReviewInvitationPolling() {
        reviewPollingGeneration += 1
        reviewPollingTask?.cancel()
        reviewPollingTask = nil
    }

    private func matchesReviewHost(_ pending: PendingReviewInvitation, settings: AppSettings) -> Bool {
        guard
            let current = try? RelayCredentials.storageKey(server: settings.externalServerURL, pairID: nil, role: nil),
            let saved = try? RelayCredentials.storageKey(server: pending.serverURL, pairID: nil, role: nil)
        else { return false }
        return current == saved && settings.deviceId == pending.hostDeviceID && pending.publicKeyID == e2eeService.keyId
    }

    private func clearReviewInvitation() {
        stopReviewInvitationPolling()
        preferences.setData(nil, Self.reviewInvitationKey)
        pendingReviewInvitation = nil
        reviewInvitationToken = nil
        reviewInvitationError = nil
    }

    /// Generate a new pairing code and register it with the server
    public func generatePairingCode() async {
        guard let settings else {
            state = .error("Settings not available")
            return
        }

        state = .generatingCode

        // Generate a 6-character alphanumeric code
        let code = generateCode()
        let expiresAt = Date().addingTimeInterval(codeExpirySeconds)

        // Register with server
        do {
            let response = try await registerCode(
                code: code,
                deviceId: settings.deviceId,
                deviceName: deviceNameClient.current()
            )

            switch response {
            case let .registered(info):
                // Code registered, now wait for iOS to complete pairing
                state = .waitingForPairing(code: code, expiresAt: expiresAt)

                // Start polling for pairing completion
                startPollingForCompletion(pairId: info.pairId)

                logger.info("Pairing code registered")
            case .paired:
                // Unexpected - registration shouldn't return paired status
                state = .error("Unexpected response from server")
                logger.error("Unexpected paired response during registration")
            case let .error(errorInfo):
                if errorInfo.code == ErrorMessage.subscriptionRequiredCode {
                    state = .error(Self.subscriptionRequiredErrorMessage)
                } else {
                    state = .error(errorInfo.message)
                }
                logger.error("Failed to register pairing code: \(errorInfo.message)")
            }
        } catch {
            state = .error("Network error: \(error.localizedDescription)")
            logger.error("Failed to register pairing code: \(error)")
        }
    }

    /// Retry a registration the relay blocked with SUBSCRIPTION_REQUIRED,
    /// now that the host's entitlement has been restored (license activated,
    /// or a status refresh observed expired→active). No-op otherwise, so
    /// ordinary activations don't spuriously open a pairing-code flow.
    public func retryAfterSubscriptionRestored() async {
        guard state == .error(Self.subscriptionRequiredErrorMessage) else { return }
        await generatePairingCode()
    }

    /// Cancel the current pairing attempt
    public func cancelPairing() {
        pollingTask?.cancel()
        pollingTask = nil
        state = .idle
        logger.info("Pairing cancelled")
    }

    /// Unpair from a specific viewer
    public func unpair(deviceId: String) async {
        guard let settings else {
            return
        }

        // Notify server (best effort, don't wait for response)
        Task {
            try? await deletePairing(pairId: deviceId)
        }

        // Remove from local state and immediately revoke active connection & egress sessions.
        settings.removePairing(id: deviceId)
        await onViewersUnpaired?([deviceId])

        logger.info("Viewer unpaired", metadata: ["deviceId": "\(deviceId)"])
    }

    /// Unpair from all viewers
    public func unpairAll() async {
        guard let settings else { return }

        pollingTask?.cancel()
        pollingTask = nil

        let removedIDs = settings.pairedViewers.map(\.id)

        // Notify server for each viewer (best effort)
        for viewerID in removedIDs {
            Task {
                try? await deletePairing(pairId: viewerID)
            }
        }

        // Clear all local state and immediately revoke all active connections & egress sessions.
        settings.clearAllPairings()
        state = .idle
        await onViewersUnpaired?(removedIDs)

        logger.info("All viewers unpaired")
    }

    /// Update partner's public key info after receiving it via WebSocket.
    /// Called by ConnectedViewerManager when viewer connects and sends its key.
    /// Automatically revokes egress authorization and resets capability whenever the partner's key changes.
    public func updatePartnerPublicKey(deviceId: String, publicKey: String, publicKeyId: String) {
        guard let settings, var viewer = settings.getPairing(id: deviceId) else { return }

        let sameKey = viewer.partnerPublicKey == publicKey && viewer.partnerPublicKeyId == publicKeyId
        viewer = PairedViewer(
            id: viewer.id,
            deviceName: viewer.deviceName,
            partnerPublicKey: publicKey,
            partnerPublicKeyId: publicKeyId,
            pairedAt: viewer.pairedAt,
            customName: viewer.customName,
            supportsStableAgentNotifications: sameKey ? viewer.supportsStableAgentNotifications : nil,
            supportsEgressClient: sameKey ? viewer.supportsEgressClient : nil,
            pairingOrigin: viewer.pairingOrigin,
            legacyPairingConfirmation: sameKey ? viewer.legacyPairingConfirmation : nil,
            egressAuthorization: sameKey ? viewer.egressAuthorization : nil,
            roomWorkflowAuthorization: sameKey ? viewer.roomWorkflowAuthorization : nil
        )
        settings.updatePairing(viewer)
        logger.info("Partner public key updated for E2EE", metadata: ["deviceId": "\(deviceId)"])
    }

    // MARK: - Private Methods

    private func generateCode() -> String {
        // Generate 6-character letter-only code (uppercase, excludes confusing I and O)
        let characters = "ABCDEFGHJKLMNPQRSTUVWXYZ"
        return String((0..<6).map { _ in characters.randomElement()! })
    }

    private func registerCode(code: String, deviceId: String, deviceName: String) async throws -> PairingResponse {
        guard let settings else {
            throw PairingError.settingsNotAvailable
        }

        let registration = PairingRegistration(
            deviceId: deviceId,
            deviceName: deviceName,
            pairingCode: code,
            publicKey: e2eeService.publicKey.base64EncodedString(),
            publicKeyId: e2eeService.keyId,
            username: ProcessInfo.processInfo.userName
        )

        return try await apiClient.register(settings.externalServerURL, registration)
    }

    private func checkPairingStatus(pairId: String) async throws -> PairingStatus {
        guard let settings else {
            throw PairingError.settingsNotAvailable
        }

        return try await apiClient.status(settings.externalServerURL, pairId)
    }

    private func deletePairing(pairId: String) async throws {
        guard let settings else { return }

        try await apiClient.delete(settings.externalServerURL, pairId)
    }

    private func startPollingForCompletion(pairId: String) {
        pollingTask?.cancel()

        pollingTask = Task { [weak self] in
            guard let self else { return }

            // Poll every 2 seconds until paired or timeout
            while !Task.isCancelled {
                // Check if code has expired
                if case let .waitingForPairing(_, expiresAt) = self.state {
                    if Date() > expiresAt {
                        await MainActor.run {
                            self.state = .error("Pairing code expired")
                        }
                        break
                    }
                }

                do {
                    let status = try await checkPairingStatus(pairId: pairId)

                    if status.pairingCompleted == true || status.viewerConnected {
                        // Viewer has completed pairing!
                        await completePairing(pairId: pairId, viewerDeviceName: status.viewerDeviceName)
                        break
                    }
                } catch {
                    // Continue polling on transient errors
                    logger.debug("Polling error: \(error)")
                }

                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func completePairing(pairId: String, viewerDeviceName: String?) async {
        guard let settings else { return }

        // Create new paired viewer without partner's public key.
        // The key will be received via WebSocket when both sides connect:
        // 1. Host registers → server responds with viewer public key in hostRegistered
        // 2. Viewer connects → server sends viewerConnected with viewer public key
        // Either path calls ConnectedViewer.establishE2EEWithPartner() and
        // persists the key via onPartnerKeyReceived → updatePartnerPublicKey().
        //
        // The device name comes from the server, which captured it when the
        // viewer called `/api/pairing/complete`. Falls back to "Viewer" only
        // when the server response somehow omitted it (older server, race).
        let viewer = PairedViewer(
            id: pairId,
            deviceName: viewerDeviceName ?? "Viewer",
            partnerPublicKey: "",
            partnerPublicKeyId: "",
            pairedAt: Date(),
            pairingOrigin: .standard
        )
        settings.addPairing(viewer)

        state = .idle

        pollingTask?.cancel()
        pollingTask = nil

        // Notify callback
        onViewerPaired?(viewer)

        logger.info("Pairing completed (partner key will be received via WebSocket)", metadata: ["pairId": "\(pairId)"])
    }

    /// Update the stored device name for a paired viewer.
    ///
    /// Called when a new viewer device name arrives over the WebSocket
    /// (`HostRegisteredMessage.viewerDeviceName` or `ViewerConnectedMessage.deviceName`)
    /// so renaming the device on iOS propagates to the macOS UI without re-pairing.
    public func updateViewerDeviceName(pairId: String, deviceName: String) {
        guard let settings, let viewer = settings.getPairing(id: pairId) else { return }
        guard viewer.deviceName != deviceName else { return }

        var updated = viewer
        updated.deviceName = deviceName
        settings.updatePairing(updated)
        logger.info("Updated paired viewer device name", metadata: [
            "pairId": "\(pairId)",
            "deviceName": "\(deviceName)",
        ])
    }
}

// MARK: - Errors

package enum PairingError: LocalizedError {
    case settingsNotAvailable
    case invalidURL
    case invalidResponse
    case reviewInvitationUnsupported
    case serverError(statusCode: Int)

    package var errorDescription: String? {
        switch self {
        case .settingsNotAvailable:
            "Settings not available"
        case .invalidURL:
            "Invalid server URL"
        case .invalidResponse:
            "Invalid server response"
        case .reviewInvitationUnsupported:
            "The Relay did not confirm a supported review invitation. Update the Relay and check its access-key settings."
        case let .serverError(statusCode):
            "Server error (status \(statusCode))"
        }
    }
}

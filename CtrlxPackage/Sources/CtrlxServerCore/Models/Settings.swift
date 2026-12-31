import AppKit
import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation

// MARK: - PreferencesService + AppSettings.Keys

extension PreferencesService {
    package func string(_ key: AppSettings.Keys) -> String? {
        string(key.rawValue)
    }

    package func setString(_ value: String?, _ key: AppSettings.Keys) {
        setString(value, key.rawValue)
    }

    package func optionalBool(_ key: AppSettings.Keys) -> Bool? {
        optionalBool(key.rawValue)
    }

    package func setBool(_ value: Bool, _ key: AppSettings.Keys) {
        setBool(value, key.rawValue)
    }

    package func optionalInt(_ key: AppSettings.Keys) -> Int? {
        optionalInt(key.rawValue)
    }

    package func setInt(_ value: Int, _ key: AppSettings.Keys) {
        setInt(value, key.rawValue)
    }

    package func optionalDouble(_ key: AppSettings.Keys) -> Double? {
        optionalDouble(key.rawValue)
    }

    package func setDouble(_ value: Double, _ key: AppSettings.Keys) {
        setDouble(value, key.rawValue)
    }

    package func data(_ key: AppSettings.Keys) -> Data? {
        data(key.rawValue)
    }

    package func setData(_ value: Data?, _ key: AppSettings.Keys) {
        setData(value, key.rawValue)
    }
}

/// Settings tab for programmatic navigation
public enum SettingsTab: String, Sendable {
    case general
    case appearance
    case keyboardShortcuts
    case browser
    case cache
    case relay
    case remoteAccess
    case remoteHosts
    case quickPhraseSync
    case voiceInput
    case sidebarLayout
    case editors
    case agents
    case workflow
    case feishu
    case about
}

/// Where terminal links open. Stored values preserve existing domain rules.
public enum BrowserLinkBehavior: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Show a confirmation dialog with an "Always do this" checkbox.
    case ask
    /// Open in a new browser tab next to the file/terminal tabs.
    case alwaysInApp
    /// Forward to the system's default browser via `NSWorkspace`.
    case alwaysInDefaultBrowser

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .ask: "Ask"
        case .alwaysInApp: "Always in Host CtrlX"
        case .alwaysInDefaultBrowser: "Always in this Mac's browser"
        }
    }
}

/// A per-domain rule that overrides ``AppSettings/browserLinkBehavior`` for
/// any http/https/ftp link whose host (case-insensitive) matches ``domain``.
///
/// Created by the user via the "Don't ask again for this domain" checkbox on
/// the link confirmation dialog, or directly from the Browser settings tab.
public struct BrowserDomainRule: Codable, Identifiable, Sendable, Hashable {
    public let id: UUID
    /// Lowercased host (e.g. `example.com`) — never `.ask`-only domains.
    public var domain: String
    public var behavior: BrowserLinkBehavior

    public init(id: UUID = UUID(), domain: String, behavior: BrowserLinkBehavior) {
        self.id = id
        self.domain = domain.lowercased()
        self.behavior = behavior
    }
}

/// macOS-specific bridge from `AppearanceMode` to `NSAppearance`. The shared
/// enum lives in `CtrlxCommon` so iOS can reuse it for
/// `.preferredColorScheme(_:)`.
public extension AppearanceMode {
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

// MARK: - Paired Viewer Model

/// Represents a paired viewer with all connection details.
/// How a viewer pairing was created. Legacy records persisted before this field
/// existed decode with `nil` and require explicit operator confirmation bound to
/// a live authenticated Mac handshake before enabling network egress.
public enum PairingOrigin: String, Codable, Sendable, Hashable {
    case standard
    case reviewInvitation
}

/// Explicit operator confirmation that a legacy pairing (`pairingOrigin == nil`)
/// belongs to a trusted personal Mac rather than an unrecorded review invitation.
/// Bound to the viewer's E2EE public key so key rotation invalidates it automatically.
public struct LegacyPairingConfirmation: Codable, Sendable, Hashable {
    public let partnerPublicKey: String
    public let partnerPublicKeyId: String
    public let confirmedAt: Date

    public init(partnerPublicKey: String, partnerPublicKeyId: String, confirmedAt: Date = Date()) {
        self.partnerPublicKey = partnerPublicKey
        self.partnerPublicKeyId = partnerPublicKeyId
        self.confirmedAt = confirmedAt
    }
}

/// Immutable snapshot captured when presenting the legacy-pairing egress confirmation dialog
/// so a concurrent disconnect, reconnect (new epoch), key rotation, or unpair cannot authorize
/// a different session or unverified key.
public struct LegacyPairingConfirmationRequest: Equatable, Sendable {
    public let viewerID: String
    public let displayName: String
    public let pairedAt: Date
    public let partnerPublicKey: String
    public let partnerPublicKeyId: String
    public let connectionEpoch: UUID

    public init(
        viewerID: String,
        displayName: String,
        pairedAt: Date,
        partnerPublicKey: String,
        partnerPublicKeyId: String,
        connectionEpoch: UUID
    ) {
        self.viewerID = viewerID
        self.displayName = displayName
        self.pairedAt = pairedAt
        self.partnerPublicKey = partnerPublicKey
        self.partnerPublicKeyId = partnerPublicKeyId
        self.connectionEpoch = connectionEpoch
    }

    public init?(viewer: PairedViewer, liveState: LiveEgressClientState) {
        guard
            case let .connected(liveKey, liveKeyID, supportsEgressClient, connectionEpoch) = liveState,
            supportsEgressClient,
            viewer.canConfirmLegacyEgressUpgrade(liveState: liveState),
            liveKey == viewer.partnerPublicKey,
            liveKeyID == viewer.partnerPublicKeyId
        else { return nil }
        self.init(
            viewerID: viewer.id,
            displayName: viewer.displayName,
            pairedAt: viewer.pairedAt,
            partnerPublicKey: viewer.partnerPublicKey,
            partnerPublicKeyId: viewer.partnerPublicKeyId,
            connectionEpoch: connectionEpoch
        )
    }
}

/// Live encrypted handshake state of a paired viewer used to gate initial legacy-pairing confirmation.
public enum LiveEgressClientState: Equatable, Sendable {
    case disconnected
    case connected(
        partnerPublicKey: String,
        partnerPublicKeyId: String,
        supportsEgressClient: Bool,
        connectionEpoch: UUID
    )
}

/// Result of confirming egress for a legacy pairing against a live handshake and key snapshot.
public enum LegacyEgressUpgradeResult: Equatable, Sendable {
    case authorized
    case rejected(LegacyEgressUpgradeRejection)
}

/// Structured rejection reason when confirming egress for a legacy pairing fails validation.
public enum LegacyEgressUpgradeRejection: Equatable, Sendable {
    case pairingNotFound
    case notEligible
    case peerNotConnected
    case peerCapabilityUnavailable
    case sessionChanged
    case keyChanged

    public var localizedMessage: String {
        switch self {
        case .pairingNotFound:
            "This viewer is no longer paired."
        case .notEligible:
            "This pairing is not eligible for legacy network egress confirmation."
        case .peerNotConnected:
            "This Mac disconnected before confirmation completed. Reconnect from the Mac viewer and try again."
        case .peerCapabilityUnavailable:
            "The connected device did not authenticate as an updated Mac egress client."
        case .sessionChanged:
            "The connection session changed before confirmation completed. Reopen the dialog and try again."
        case .keyChanged:
            "This device's encryption key changed while confirming. Reopen the dialog after verifying the new key."
        }
    }
}

/// Public-key-bound authorization allowing a paired Mac Viewer to use this Host
/// as an encrypted Relay v2 network egress gateway.
public struct ViewerEgressAuthorization: Codable, Sendable, Hashable {
    public let partnerPublicKey: String
    public let partnerPublicKeyId: String
    public let authorizedAt: Date

    public init(partnerPublicKey: String, partnerPublicKeyId: String, authorizedAt: Date = Date()) {
        self.partnerPublicKey = partnerPublicKey
        self.partnerPublicKeyId = partnerPublicKeyId
        self.authorizedAt = authorizedAt
    }
}

/// Public-key-bound authorization allowing a paired Coordinator Host (connected as a
/// paired Viewer) to orchestrate cross-Host Room Workflows on this Participant Host.
/// Default is OFF (`nil`). Key rotation, unpair, or explicit revocation immediately
/// invalidates authorization for new delegated writes.
public struct ViewerRoomWorkflowAuthorization: Codable, Sendable, Hashable {
    public let partnerPublicKey: String
    public let partnerPublicKeyId: String
    public let allowsAllRooms: Bool
    public let allowedRoomIDs: Set<UUID>
    public let authorizedAt: Date

    public init(
        partnerPublicKey: String,
        partnerPublicKeyId: String,
        allowsAllRooms: Bool,
        allowedRoomIDs: Set<UUID> = [],
        authorizedAt: Date = Date()
    ) {
        self.partnerPublicKey = partnerPublicKey
        self.partnerPublicKeyId = partnerPublicKeyId
        self.allowsAllRooms = allowsAllRooms
        self.allowedRoomIDs = allowsAllRooms ? [] : allowedRoomIDs
        self.authorizedAt = authorizedAt
    }
}

///
/// Each viewer paired with the host app has its own unique `pairId`,
/// cryptographic keys for E2EE, and connection state.
public struct PairedViewer: Codable, Identifiable, Sendable, Hashable {
    // MARK: - Properties

    /// Unique pair identifier (also serves as Identifiable id)
    public let id: String

    /// Display name of the viewer.
    /// Mutable so the viewer can rename their device on the iOS app and have
    /// the host pick up the new name without re-pairing.
    public var deviceName: String

    /// Partner's public key for E2EE (Base64-encoded)
    public let partnerPublicKey: String

    /// Partner's public key ID for E2EE
    public let partnerPublicKeyId: String

    /// When this pairing was established
    public let pairedAt: Date

    /// Optional custom name set by user for this device
    public var customName: String?

    /// Last authenticated Hello for this pairing's public key. Nil on older records.
    public var supportsStableAgentNotifications: Bool?

    /// Last authenticated Hello egress-client capability for this pairing's public key
    /// (true only for macOS viewers; false for iOS/iPadOS; nil before first handshake or after key change).
    public var supportsEgressClient: Bool?

    /// Origin of this pairing. `.reviewInvitation` is never eligible for egress;
    /// `nil` (legacy) requires an explicit key-bound `legacyPairingConfirmation`.
    public let pairingOrigin: PairingOrigin?

    /// Explicit operator confirmation for a legacy pairing (`pairingOrigin == nil`),
    /// bound to the viewer's E2EE public key. Preserved across egress revoke and cleared on key rotation.
    public var legacyPairingConfirmation: LegacyPairingConfirmation?

    /// Explicit egress authorization bound to this viewer's E2EE public key.
    public var egressAuthorization: ViewerEgressAuthorization?

    /// Explicit cross-Host Room Workflow delegation authorization bound to this
    /// viewer's E2EE public key. Default is `nil` (disabled).
    public var roomWorkflowAuthorization: ViewerRoomWorkflowAuthorization?

    // MARK: - Computed Properties

    /// Display name for UI (custom name if set, otherwise device name)
    public var displayName: String {
        customName ?? deviceName
    }

    private var hasVerifiedEgressClientKey: Bool {
        !partnerPublicKey.isEmpty
            && !partnerPublicKeyId.isEmpty
            && supportsEgressClient == true
    }

    /// True only for a legacy pairing (`pairingOrigin == nil`) whose explicit operator
    /// confirmation matches the current non-empty partner E2EE public key.
    public var isLegacyPairingConfirmed: Bool {
        guard
            pairingOrigin == nil,
            !partnerPublicKey.isEmpty,
            !partnerPublicKeyId.isEmpty,
            let confirmation = legacyPairingConfirmation
        else { return false }
        return confirmation.partnerPublicKey == partnerPublicKey
            && confirmation.partnerPublicKeyId == partnerPublicKeyId
    }

    /// True when this viewer may be authorized directly for egress without an additional
    /// legacy confirmation dialog (either a new `.standard` Mac pairing or a legacy Mac
    /// pairing already confirmed for its current public key).
    public var isEligibleForEgressAuthorization: Bool {
        guard hasVerifiedEgressClientKey else { return false }
        switch pairingOrigin {
        case .standard:
            return true
        case nil:
            return isLegacyPairingConfirmed
        case .reviewInvitation:
            return false
        }
    }

    /// True ONLY when this unconfirmed legacy pairing (`pairingOrigin == nil`, verified
    /// key, `supportsEgressClient == true`) matches a currently connected, encrypted Mac
    /// handshake (`liveState`).
    public func canConfirmLegacyEgressUpgrade(liveState: LiveEgressClientState) -> Bool {
        guard
            pairingOrigin == nil,
            hasVerifiedEgressClientKey,
            !isLegacyPairingConfirmed
        else { return false }
        guard case let .connected(liveKey, liveKeyID, supportsEgressClient, _) = liveState else {
            return false
        }
        return supportsEgressClient
            && liveKey == partnerPublicKey
            && liveKeyID == partnerPublicKeyId
    }

    /// True only when eligible and authorization matches the current partner public key.
    public var isEgressAuthorized: Bool {
        guard
            isEligibleForEgressAuthorization,
            let auth = egressAuthorization
        else { return false }
        return auth.partnerPublicKey == partnerPublicKey
            && auth.partnerPublicKeyId == partnerPublicKeyId
    }

    /// Review invitations and pairings without a verified E2EE key cannot be delegated
    /// cross-Host Room Workflow execution.
    public var isEligibleForRoomWorkflowAuthorization: Bool {
        pairingOrigin != .reviewInvitation
            && !partnerPublicKey.isEmpty
            && !partnerPublicKeyId.isEmpty
    }

    /// True when this viewer holds a valid, key-bound Room Workflow authorization
    /// covering all Rooms or at least one explicit Room ID.
    public var isRoomWorkflowAuthorizedForAnyRoom: Bool {
        guard
            isEligibleForRoomWorkflowAuthorization,
            let auth = roomWorkflowAuthorization,
            auth.partnerPublicKey == partnerPublicKey,
            auth.partnerPublicKeyId == partnerPublicKeyId
        else { return false }
        return auth.allowsAllRooms || !auth.allowedRoomIDs.isEmpty
    }

    /// Verifies that this viewer is explicitly authorized for `roomID` under the exact
    /// live E2EE public key and key ID from the active connection.
    public func isRoomWorkflowAuthorized(
        for roomID: UUID,
        livePublicKey: String,
        liveKeyID: String
    ) -> Bool {
        guard
            isEligibleForRoomWorkflowAuthorization,
            !livePublicKey.isEmpty,
            !liveKeyID.isEmpty,
            livePublicKey == partnerPublicKey,
            liveKeyID == partnerPublicKeyId,
            let auth = roomWorkflowAuthorization,
            auth.partnerPublicKey == livePublicKey,
            auth.partnerPublicKeyId == liveKeyID
        else { return false }
        return auth.allowsAllRooms || auth.allowedRoomIDs.contains(roomID)
    }

    // MARK: - Initialization

    public init(
        id: String,
        deviceName: String,
        partnerPublicKey: String,
        partnerPublicKeyId: String,
        pairedAt: Date = Date(),
        customName: String? = nil,
        supportsStableAgentNotifications: Bool? = nil,
        supportsEgressClient: Bool? = nil,
        pairingOrigin: PairingOrigin? = nil,
        legacyPairingConfirmation: LegacyPairingConfirmation? = nil,
        egressAuthorization: ViewerEgressAuthorization? = nil,
        roomWorkflowAuthorization: ViewerRoomWorkflowAuthorization? = nil
    ) {
        self.id = id
        self.deviceName = deviceName
        self.partnerPublicKey = partnerPublicKey
        self.partnerPublicKeyId = partnerPublicKeyId
        self.pairedAt = pairedAt
        self.customName = customName
        self.supportsStableAgentNotifications = supportsStableAgentNotifications
        self.supportsEgressClient = supportsEgressClient
        self.pairingOrigin = pairingOrigin
        self.legacyPairingConfirmation = legacyPairingConfirmation
        self.egressAuthorization = egressAuthorization
        self.roomWorkflowAuthorization = roomWorkflowAuthorization
    }
}

/// Application settings with persistent storage
@Observable
@MainActor
final public class AppSettings {
    /// Observable mirror of `keyboardShortcuts.isRecording` so lower runtime layers
    /// (e.g. `OrbiePanelController`) stay decoupled from `CtrlxCommon`.
    package var isRecordingKeyboardShortcut = false
    @ObservationIgnored package var keyboardShortcutsStorage: AnyObject?
    @ObservationIgnored package var onOrbieShortcutRawChanged: (@MainActor (String?) -> Void)?
    /// Device-local library shared by all panes scenes, including remote viewers.
    package let quickPhrases = QuickPhraseStore()
    package let voiceCorrection = VoiceCorrectionSettings()
    @ObservationIgnored private var quickPhrasePairingsLoaded = false

    // MARK: - Dependencies

    /// Preferences service for persistent storage
    @ObservationIgnored
    @Dependency(PreferencesService.self) package var preferences

    @ObservationIgnored
    @Dependency(LoginItemService.self) private var loginItemService

    // MARK: - UI State (transient, not persisted)

    /// Currently selected settings tab (for programmatic navigation)
    public var selectedSettingsTab: SettingsTab = .general

    package var orbieShortcutRaw: String? {
        didSet {
            preferences.setString(orbieShortcutRaw, Keys.orbieShortcut)
            onOrbieShortcutRawChanged?(orbieShortcutRaw)
        }
    }

    // MARK: - Terminal Settings

    /// Font name for terminal display
    public var fontName: String = Defaults.fontName {
        didSet { preferences.setString(fontName, Keys.fontName) }
    }

    /// Font size for terminal display
    public var fontSize: Double = Defaults.fontSize {
        didSet { preferences.setDouble(fontSize, Keys.fontSize) }
    }

    /// Number of scrollback lines to keep
    public var scrollbackLines: Int = Defaults.scrollbackLines {
        didSet { preferences.setInt(scrollbackLines, Keys.scrollbackLines) }
    }

    /// Resolved colors also drive workbench surfaces, terminal rendering and tmux OSC declarations.
    public var theme: TerminalTheme {
        appearancePreset.terminalTheme(isSystemDark: isSystemDarkAppearance)
    }

    /// Whether the selected session row uses the system accent color.
    public var highlightSelectedSidebarSession: Bool = Defaults.highlightSelectedSidebarSession {
        didSet { preferences.setBool(highlightSelectedSidebarSession, Keys.highlightSelectedSidebarSession) }
    }

    // MARK: - Appearance Settings

    public var experimentalAgentChatEnabled = false {
        didSet { preferences.setBool(experimentalAgentChatEnabled, Keys.experimentalAgentChatEnabled) }
    }

    public var appearancePreset: AppearancePreset = .system {
        didSet {
            preferences.setString(appearancePreset.rawValue, Keys.appearancePreset)
            applyAppearance()
        }
    }

    private var isSystemDarkAppearance: Bool = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?

    /// Called after launch once NSApp exists; observing the app avoids feedback from themed windows.
    public func applyAppearance() {
        guard let app = NSApp else { return }
        app.appearance = appearancePreset.appearanceMode.nsAppearance
        updateSystemAppearance()
        if appearanceObservation == nil {
            appearanceObservation = app.observe(\.effectiveAppearance) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.updateSystemAppearance() }
            }
        }
    }

    private func updateSystemAppearance() {
        guard let app = NSApp else { return }
        isSystemDarkAppearance = app.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    // MARK: - Behavior Settings

    package var workflowRetryRuleOverrides: [String: Bool] = [:] {
        didSet {
            if let data = try? JSONEncoder().encode(workflowRetryRuleOverrides) {
                preferences.setData(data, Keys.workflowRetryRuleOverrides)
            }
        }
    }

    package var enabledWorkflowRetryRules: Set<AgentWorkflowRetryRule> {
        Set(AgentWorkflowRetryRule.allCases.filter(isWorkflowRetryEnabled))
    }

    package var workflowRetryAgentTypes: [String: [String]] = [:] {
        didSet {
            if let data = try? JSONEncoder().encode(workflowRetryAgentTypes) {
                preferences.setData(data, Keys.workflowRetryAgentTypes)
            }
        }
    }

    package var workflowRetryConfiguration: AgentWorkflowRetryConfiguration {
        .init(enabledRules: enabledWorkflowRetryRules, agentTypesByRule: workflowRetryAgentTypes.mapValues { Set($0) }, limitsByRule: workflowRetryLimits)
    }

    package var workflowRetryLimits: [String: Int] = [:] {
        didSet {
            if let data = try? JSONEncoder().encode(workflowRetryLimits) {
                preferences.setData(data, Keys.workflowRetryLimits)
            }
        }
    }

    package func workflowRetryLimit(for rule: AgentWorkflowRetryRule) -> Int? {
        workflowRetryConfiguration.retryLimit(for: rule)
    }

    package func setWorkflowRetryLimit(_ limit: Int?, for rule: AgentWorkflowRetryRule) {
        workflowRetryLimits[rule.rawValue] = limit.map { max(1, $0) } ?? 0
    }

    package func workflowRetryAgentTypes(for rule: AgentWorkflowRetryRule) -> Set<String>? {
        workflowRetryAgentTypes[rule.rawValue].map { Set($0) }
    }

    package func setWorkflowRetryAgentTypes(_ types: Set<String>?, for rule: AgentWorkflowRetryRule) {
        workflowRetryAgentTypes[rule.rawValue] = types?.sorted()
    }

    package func setWorkflowRetryAgentSelected(_ selected: Bool, pluginID: String, for rule: AgentWorkflowRetryRule, allPluginIDs: Set<String>) {
        var types = workflowRetryAgentTypes(for: rule) ?? allPluginIDs
        if selected {
            types.insert(pluginID)
        } else {
            types.remove(pluginID)
        }
        setWorkflowRetryAgentTypes(types, for: rule)
    }

    package func isWorkflowRetryEnabled(_ rule: AgentWorkflowRetryRule) -> Bool {
        workflowRetryRuleOverrides[rule.rawValue] ?? rule.isEnabledByDefault
    }

    package func setWorkflowRetryEnabled(_ enabled: Bool, for rule: AgentWorkflowRetryRule) {
        workflowRetryRuleOverrides[rule.rawValue] = enabled
    }

    package var workflowStallCheckInEnabled: Bool = AgentWorkflowStallConfiguration.defaultEnabled {
        didSet {
            preferences.setBool(workflowStallCheckInEnabled, Keys.workflowStallCheckInEnabled)
        }
    }

    package var workflowStallBackgroundMinutes: Int = AgentWorkflowStallConfiguration.defaultBackgroundSilenceMinutes {
        didSet {
            let clamped = min(
                max(workflowStallBackgroundMinutes, AgentWorkflowStallConfiguration.minimumSilenceMinutes),
                AgentWorkflowStallConfiguration.maximumSilenceMinutes
            )
            if workflowStallBackgroundMinutes != clamped {
                workflowStallBackgroundMinutes = clamped
                return
            }
            preferences.setInt(workflowStallBackgroundMinutes, Keys.workflowStallBackgroundMinutes)
        }
    }

    package var workflowStallGeneralMinutes: Int = AgentWorkflowStallConfiguration.defaultGeneralSilenceMinutes {
        didSet {
            let clamped = min(
                max(workflowStallGeneralMinutes, AgentWorkflowStallConfiguration.minimumSilenceMinutes),
                AgentWorkflowStallConfiguration.maximumSilenceMinutes
            )
            if workflowStallGeneralMinutes != clamped {
                workflowStallGeneralMinutes = clamped
                return
            }
            preferences.setInt(workflowStallGeneralMinutes, Keys.workflowStallGeneralMinutes)
        }
    }

    package var workflowStallMaxCheckIns: Int = AgentWorkflowStallConfiguration.defaultMaxCheckIns {
        didSet {
            let clamped = min(max(workflowStallMaxCheckIns, 0), AgentWorkflowStallConfiguration.maximumCheckIns)
            if workflowStallMaxCheckIns != clamped {
                workflowStallMaxCheckIns = clamped
                return
            }
            preferences.setInt(workflowStallMaxCheckIns, Keys.workflowStallMaxCheckIns)
        }
    }

    package var workflowStallConfiguration: AgentWorkflowStallConfiguration {
        .init(
            isEnabled: workflowStallCheckInEnabled,
            backgroundSilenceSeconds: TimeInterval(workflowStallBackgroundMinutes * 60),
            generalSilenceSeconds: TimeInterval(workflowStallGeneralMinutes * 60),
            maxCheckIns: workflowStallMaxCheckIns
        )
    }

    package func restoreWorkflowStallDefaults() {
        workflowStallCheckInEnabled = AgentWorkflowStallConfiguration.defaultEnabled
        workflowStallBackgroundMinutes = AgentWorkflowStallConfiguration.defaultBackgroundSilenceMinutes
        workflowStallGeneralMinutes = AgentWorkflowStallConfiguration.defaultGeneralSilenceMinutes
        workflowStallMaxCheckIns = AgentWorkflowStallConfiguration.defaultMaxCheckIns
    }

    /// Whether non-Agent local shell/script callers can run Tier 3A/3B operator CLI write commands.
    /// Read-only queries and Agent-self commands remain available when off.
    public var operatorCLIEnabled: Bool = Defaults.operatorCLIEnabled {
        didSet {
            preferences.setBool(operatorCLIEnabled, Keys.operatorCLIEnabled)
        }
    }

    /// Maximum number of concurrent queued Swift compilation jobs (1...host CPU cores).
    public var swiftBuildQueueMaxParallel: Int = Defaults.swiftBuildQueueMaxParallel {
        didSet {
            let clamped = Self.clampSwiftBuildQueueMaxParallel(swiftBuildQueueMaxParallel)
            if swiftBuildQueueMaxParallel != clamped {
                swiftBuildQueueMaxParallel = clamped
                return
            }
            preferences.setInt(clamped, Keys.swiftBuildQueueMaxParallel)
            if !isSyncingSwiftBuildQueueFromService {
                onSwiftBuildQueueConfigurationChanged?()
            }
        }
    }

    /// Configured per-build compiler jobs (`0` = Auto = `max(1, cores / maxParallel)`, or `1...cores`).
    public var swiftBuildQueueCompilerJobs: Int = Defaults.swiftBuildQueueCompilerJobs {
        didSet {
            let clamped = Self.clampSwiftBuildQueueCompilerJobs(swiftBuildQueueCompilerJobs)
            if swiftBuildQueueCompilerJobs != clamped {
                swiftBuildQueueCompilerJobs = clamped
                return
            }
            preferences.setInt(clamped, Keys.swiftBuildQueueCompilerJobs)
            if !isSyncingSwiftBuildQueueFromService {
                onSwiftBuildQueueConfigurationChanged?()
            }
        }
    }

    @ObservationIgnored package var onSwiftBuildQueueConfigurationChanged: (@MainActor () -> Void)?
    @ObservationIgnored private var isSyncingSwiftBuildQueueFromService = false

    package func applySwiftBuildQueueConfiguration(_ configuration: SwiftBuildQueueConfiguration) {
        isSyncingSwiftBuildQueueFromService = true
        defer { isSyncingSwiftBuildQueueFromService = false }
        swiftBuildQueueMaxParallel = configuration.maxConcurrentJobs
        swiftBuildQueueCompilerJobs = configuration.configuredCompilerJobs
    }

    public static func clampSwiftBuildQueueMaxParallel(_ value: Int, hostProcessorCount: Int = SwiftBuildCommandPlanner.defaultHostProcessorCount()) -> Int {
        min(max(1, value), max(1, hostProcessorCount))
    }

    public static func clampSwiftBuildQueueCompilerJobs(_ value: Int, hostProcessorCount: Int = SwiftBuildCommandPlanner.defaultHostProcessorCount()) -> Int {
        min(max(0, value), max(1, hostProcessorCount))
    }

    /// Host-owned defaults for newly detected Agent sessions; live pane overrides stay independent.
    package var yoloModeDefaultPluginIDs: Set<String> = [] {
        didSet {
            if let data = try? JSONEncoder().encode(yoloModeDefaultPluginIDs.sorted()) {
                preferences.setData(data, Keys.yoloModeDefaultPluginIDs)
            }
        }
    }

    /// App-wide diagnostics, stored locally on this device.
    public var debugModeEnabled = false {
        didSet {
            preferences.setBool(debugModeEnabled, Keys.debugModeEnabled)
            onDebugModeChanged?(debugModeEnabled)
        }
    }

    @ObservationIgnored package var onDebugModeChanged: (@MainActor (Bool) -> Void)?

    /// Whether to open the panes window when the app launches
    public var openPanesWindowOnLaunch: Bool = Defaults.openPanesWindowOnLaunch {
        didSet { preferences.setBool(openPanesWindowOnLaunch, Keys.openPanesWindowOnLaunch) }
    }

    /// Whether to show the status bar in mirror windows
    public var showStatusBar: Bool = Defaults.showStatusBar {
        didSet { preferences.setBool(showStatusBar, Keys.showStatusBar) }
    }

    /// Whether to auto-reconnect on connection loss
    public var autoReconnect: Bool = Defaults.autoReconnect {
        didSet { preferences.setBool(autoReconnect, Keys.autoReconnect) }
    }

    /// Whether CtrlX prevents idle system sleep while running.
    public var preventIdleSleep: Bool = Defaults.preventIdleSleep {
        didSet {
            preferences.setBool(preventIdleSleep, Keys.preventIdleSleep)
            onPreventIdleSleepChanged?(preventIdleSleep)
        }
    }

    @ObservationIgnored package var onPreventIdleSleepChanged: (@MainActor (Bool) -> Void)?

    /// Whether to automatically copy selected text to the clipboard when the mouse is released
    public var autoCopyOnSelect: Bool = Defaults.autoCopyOnSelect {
        didSet { preferences.setBool(autoCopyOnSelect, Keys.autoCopyOnSelect) }
    }

    /// Whether to automatically sync default Agent tab titles from each Agent's
    /// verified native session title. Manually renamed tabs are always locked.
    public var autoSyncAgentSessionTitle: Bool = Defaults.autoSyncAgentSessionTitle {
        didSet {
            preferences.setBool(autoSyncAgentSessionTitle, Keys.autoSyncAgentSessionTitle)
            onAutoSyncAgentSessionTitleChanged?(autoSyncAgentSessionTitle)
        }
    }

    @ObservationIgnored package var onAutoSyncAgentSessionTitleChanged: (@MainActor (Bool) -> Void)?

    /// Whether clicking a file:// link in the terminal opens the file in a new tab
    /// instead of forwarding the URL to the system (which would open it in the browser).
    public var openClickedFileInNewTab: Bool = Defaults.openClickedFileInNewTab {
        didSet { preferences.setBool(openClickedFileInNewTab, Keys.openClickedFileInNewTab) }
    }

    /// Always open new file tabs on the split-view right pane (issue #498).
    /// Off by default; when enabled, opening a file via terminal click or any
    /// other path routes the new tab to the right side instead of the left.
    public var alwaysOpenFilesInSplit: Bool = Defaults.alwaysOpenFilesInSplit {
        didSet { preferences.setBool(alwaysOpenFilesInSplit, Keys.alwaysOpenFilesInSplit) }
    }

    /// Whether directory pickers and newly created Files tabs show hidden
    /// dotfiles and directories by default. Existing tabs and saved snapshots
    /// retain their own choice.
    public var showHiddenFilesByDefault: Bool = Defaults.showHiddenFilesByDefault {
        didSet { preferences.setBool(showHiddenFilesByDefault, Keys.showHiddenFilesByDefault) }
    }

    /// Where a clicked http/https/ftp link in the terminal should open.
    /// `.ask` shows a confirmation dialog with a remember-my-choice toggle that
    /// flips this setting on the user's behalf.
    public var browserLinkBehavior: BrowserLinkBehavior = Defaults.browserLinkBehavior {
        didSet { preferences.setString(browserLinkBehavior.rawValue, Keys.browserLinkBehavior) }
    }

    /// Per-domain overrides for ``browserLinkBehavior``.
    ///
    /// Looked up case-insensitively by URL host before the global setting is
    /// consulted, so e.g. `example.com` can be forced to always open in-app
    /// while every other host still goes through the dialog.
    public var browserDomainRules: [BrowserDomainRule] = [] {
        didSet { saveBrowserDomainRules() }
    }

    /// Always open new in-app browser tabs on the split-view right pane
    /// (issue #498). Off by default; when enabled, terminal links resolved to
    /// in-app tabs land on the right side.
    public var alwaysOpenLinksInSplit: Bool = Defaults.alwaysOpenLinksInSplit {
        didSet { preferences.setBool(alwaysOpenLinksInSplit, Keys.alwaysOpenLinksInSplit) }
    }

    /// Open Quick Fork (`Fork in Place`) beside the source terminal in a 1:1
    /// split view instead of as a new tab in the current side. Off by default.
    public var openQuickForkInSplit: Bool = Defaults.openQuickForkInSplit {
        didSet { preferences.setBool(openQuickForkInSplit, Keys.openQuickForkInSplit) }
    }

    /// Delay before attempting reconnection (in seconds)
    public var reconnectDelay: Int = Defaults.reconnectDelay {
        didSet { preferences.setInt(reconnectDelay, Keys.reconnectDelay) }
    }

    // MARK: - tmux Settings

    package private(set) var pendingTmuxConfiguration: TmuxSettingsDraft?

    package var savedTmuxConfiguration: TmuxSettingsDraft {
        pendingTmuxConfiguration ?? .init(tmuxPath: tmuxPath, socketPath: tmuxSocket)
    }

    package func saveTmuxConfigurationForNextLaunch(_ configuration: TmuxSettingsDraft) {
        // Existing control clients retain their launch configuration. Persist the
        // next launch without changing settings read by live terminal launchers.
        preferences.setString(configuration.tmuxPath, Keys.tmuxPath)
        preferences.setString(configuration.socketPath, Keys.tmuxSocket)
        let running = TmuxSettingsDraft(tmuxPath: tmuxPath, socketPath: tmuxSocket)
        pendingTmuxConfiguration = configuration == running ? nil : configuration
    }

    /// Path to tmux binary
    public var tmuxPath: String = Defaults.tmuxPath {
        didSet { preferences.setString(tmuxPath, Keys.tmuxPath) }
    }

    /// tmux socket path (empty for default)
    public var tmuxSocket: String = Defaults.tmuxSocket {
        didSet { preferences.setString(tmuxSocket, Keys.tmuxSocket) }
    }

    /// Terminal application to use for attaching to sessions
    public var terminalApp: TerminalApp = Defaults.terminalApp {
        didSet { preferences.setString(terminalApp.rawValue, Keys.terminalApp) }
    }

    /// Path to custom terminal application (when terminalApp is .custom)
    public var customTerminalPath: String = Defaults.customTerminalPath {
        didSet { preferences.setString(customTerminalPath, Keys.customTerminalPath) }
    }

    // MARK: - Remote Access Settings

    /// URL of the external relay server
    public var externalServerURL: String = Defaults.externalServerURL {
        didSet { preferences.setString(externalServerURL, Keys.externalServerURL) }
    }

    /// All paired viewers
    public private(set) var pairedViewers: [PairedViewer] = [] {
        didSet {
            savePairedViewers()
            updateQuickPhraseSyncPairings()
        }
    }

    /// All paired hosts (for viewing remote hosts)
    public private(set) var pairedHosts: [PairedHost] = [] {
        didSet {
            savePairedHosts()
            updateQuickPhraseSyncPairings()
        }
    }

    /// Viewer-local session order, isolated by remote host pair ID.
    public private(set) var remoteSessionOrderByHost: [String: [String]] = [:] {
        didSet { saveRemoteSessionOrder() }
    }

    /// Whether to automatically connect to relay server on launch
    public var autoConnectToServer: Bool = Defaults.autoConnectToServer {
        didSet { preferences.setBool(autoConnectToServer, Keys.autoConnectToServer) }
    }

    /// Unique device identifier for this host (generated on first launch)
    public var deviceId = "" {
        didSet { preferences.setString(deviceId, Keys.deviceId) }
    }

    /// Trial-expiry notifications already fired, as "\(unix-expiry)-\(hours)"
    /// tokens (e.g. "1800000000-48") so a new trial re-arms both thresholds.
    public var trialAlertsFired: [String] = Defaults.trialAlertsFired {
        didSet {
            if let data = try? JSONEncoder().encode(trialAlertsFired) {
                preferences.setData(data, Keys.trialAlertsFired)
            }
        }
    }

    /// Host A network egress gateway policy (allowlist, upstream mode, explicit trust).
    public var egressGatewayPolicy = EgressGatewayPolicy() {
        didSet {
            if let data = try? JSONEncoder().encode(egressGatewayPolicy) {
                preferences.setData(data, Keys.egressGatewayPolicy)
            }
        }
    }

    /// Host B per-remote-Host local fixed-port egress proxy configurations, keyed by `pairId`.
    public private(set) var localEgressProxyConfigs: [String: LocalEgressProxyConfig] = [:] {
        didSet {
            if let data = try? JSONEncoder().encode(localEgressProxyConfigs) {
                preferences.setData(data, Keys.localEgressProxyConfigs)
            }
        }
    }

    /// Designated Primary Mac Host pair ID for Workspace Projects in self-hosted `open` Relay mode.
    /// When `nil`, this Mac acts as its own Primary Project Host.
    public var primaryRoomHostPairID: String? {
        didSet { preferences.setString(primaryRoomHostPairID, Keys.primaryRoomHostPairID) }
    }

    // MARK: - Sidebar Layout Settings

    /// Ordered list of fields to display in sidebar session rows
    public var sidebarFields: [SidebarField] = SidebarField.defaultFields {
        didSet { saveSidebarFields() }
    }

    /// Ordered list of fields to display in sidebar terminal rows (no Claude session)
    public var sidebarTerminalFields: [SidebarField] = SidebarField.defaultTerminalFields {
        didSet { saveSidebarTerminalFields() }
    }

    /// How sessions are sorted in the sidebar
    public var sidebarSortMode: SidebarSortMode = .statusPriority {
        didSet { preferences.setString(sidebarSortMode.rawValue, Keys.sidebarSortMode) }
    }

    /// Device-local rank; an empty order uses `sidebarSortMode`.
    public private(set) var localSessionOrder: [String] = [] {
        didSet {
            guard let data = try? JSONEncoder().encode(localSessionOrder) else { return }
            preferences.setData(data, Keys.localSessionOrder)
        }
    }

    /// Explicit sidebar grouping preference; `nil` defaults to `.activityFirst`
    /// when remote hosts are paired and `.byHost` when local-only.
    public var sidebarGroupingMode: RoomGroupingMode? {
        didSet { preferences.setString(sidebarGroupingMode?.rawValue, Keys.sidebarGroupingMode) }
    }

    public var effectiveSidebarGroupingMode: RoomGroupingMode {
        sidebarGroupingMode ?? (hasRemoteHosts ? .activityFirst : .byHost)
    }

    /// Host keys (`"local"` or remote `pairId`) explicitly collapsed in the sidebar.
    public private(set) var collapsedSidebarHostIDs: Set<String> = [] {
        didSet {
            guard let data = try? JSONEncoder().encode(Array(collapsedSidebarHostIDs).sorted()) else { return }
            preferences.setData(data, Keys.collapsedSidebarHostIDs)
        }
    }

    /// Whether the collapsible cross-Host Recent section is collapsed in the sidebar.
    public var isRecentRoomsSectionCollapsed = false {
        didSet { preferences.setBool(isRecentRoomsSectionCollapsed, Keys.isRecentRoomsSectionCollapsed) }
    }

    /// How long inactive rooms stay in the sidebar Recent section on this Mac.
    public var recentRoomsRetention: RecentRoomsRetention = .defaultValue {
        didSet { preferences.setString(recentRoomsRetention.rawValue, Keys.recentRoomsRetention) }
    }

    /// Device-local visit timestamps used alongside Host activity for the Recent section.
    public private(set) var roomVisitHistory = RoomVisitHistory() {
        didSet { preferences.setData(roomVisitHistory.encoded(), Keys.roomVisitHistory) }
    }

    // MARK: - External Editor Settings

    /// External editors the user can pick to open files with.
    ///
    /// On first launch this is empty; ``seedEditorsIfEmpty(using:)`` populates
    /// it with the installed editors from ``EditorClient/detectInstalledKnownEditors``.
    public var editors: [EditorConfiguration] = [] {
        didSet { saveEditors() }
    }

    /// Whether we've already attempted the first-launch editor seeding. Persisted
    /// so we don't re-seed an empty list when the user has explicitly removed all
    /// of them.
    public var hasSeededEditors: Bool = Defaults.hasSeededEditors {
        didSet { preferences.setBool(hasSeededEditors, Keys.hasSeededEditors) }
    }

    // MARK: - In-App Prompt Editor (Ctrl-G)

    /// How CtrlX handles the in-app prompt editor (Ctrl-G) when the user's
    /// shell config clobbers the `$VISUAL` CtrlX sets on tmux panes.
    ///
    /// `.ask` re-probes each launch and surfaces a consent dialog on the first
    /// detected conflict; `.overrideInCtrlxSessions` types `export VISUAL=…`
    /// into CtrlX's shell panes; `.useMyEditor` leaves the user's editor
    /// alone and stops asking. Source of truth — `AppCoordinator` mirrors it onto
    /// `TmuxService.overrideVisualInShellPanes`. See issue #591.
    public var editorOverrideMode: EditorOverrideMode = Defaults.editorOverrideMode {
        didSet { preferences.setString(editorOverrideMode.rawValue, Keys.editorOverrideMode) }
    }

    // MARK: - Launch at Login Settings

    package var workspaceRecoveryMode: WorkspaceRecoveryMode = .layoutAndAgents {
        didSet { preferences.setString(workspaceRecoveryMode.rawValue, Keys.workspaceRecoveryMode) }
    }

    public var restoresWorkspaceOnLaunch: Bool {
        workspaceRecoveryMode != .disabled
    }

    /// Whether the app should launch at login (synced with system login items)
    public var launchAtLogin: Bool = Defaults.launchAtLogin {
        didSet { preferences.setBool(launchAtLogin, Keys.launchAtLogin) }
    }

    /// Whether the user has been asked about launching at login
    public var hasAskedAboutLaunchAtLogin: Bool = Defaults.hasAskedAboutLaunchAtLogin {
        didSet { preferences.setBool(hasAskedAboutLaunchAtLogin, Keys.hasAskedAboutLaunchAtLogin) }
    }

    public var askToHandleIPAFiles = true {
        didSet { preferences.setBool(askToHandleIPAFiles, Keys.askToHandleIPAFiles) }
    }

    /// Records the introduction, not the macOS permission (which has no public query API).
    package var hasShownFullDiskAccessPrompt = false {
        didSet { preferences.setBool(hasShownFullDiskAccessPrompt, Keys.hasShownFullDiskAccessPrompt) }
    }

    package func takeFullDiskAccessPrompt(isReady: Bool, isActive: Bool, isTesting: Bool) -> Bool {
        guard isReady, isActive, !isTesting, !hasShownFullDiskAccessPrompt else { return false }
        hasShownFullDiskAccessPrompt = true
        return true
    }

    // MARK: - Initialization

    public init() {
        if let data = preferences.data(Keys.workflowRetryLimits), let saved = try? JSONDecoder().decode([String: Int].self, from: data) {
            self.workflowRetryLimits = saved
        }
        if let data = preferences.data(Keys.workflowRetryAgentTypes), let saved = try? JSONDecoder().decode([String: [String]].self, from: data) {
            self.workflowRetryAgentTypes = saved
        }
        if let data = preferences.data(Keys.workflowRetryRuleOverrides), let saved = try? JSONDecoder().decode([String: Bool].self, from: data) {
            self.workflowRetryRuleOverrides = saved
        }
        self.workflowStallCheckInEnabled = preferences.optionalBool(Keys.workflowStallCheckInEnabled)
            ?? AgentWorkflowStallConfiguration.defaultEnabled
        self.workflowStallBackgroundMinutes = min(
            max(
                preferences.optionalInt(Keys.workflowStallBackgroundMinutes)
                    ?? AgentWorkflowStallConfiguration.defaultBackgroundSilenceMinutes,
                AgentWorkflowStallConfiguration.minimumSilenceMinutes
            ),
            AgentWorkflowStallConfiguration.maximumSilenceMinutes
        )
        self.workflowStallGeneralMinutes = min(
            max(
                preferences.optionalInt(Keys.workflowStallGeneralMinutes)
                    ?? AgentWorkflowStallConfiguration.defaultGeneralSilenceMinutes,
                AgentWorkflowStallConfiguration.minimumSilenceMinutes
            ),
            AgentWorkflowStallConfiguration.maximumSilenceMinutes
        )
        self.workflowStallMaxCheckIns = min(
            max(
                preferences.optionalInt(Keys.workflowStallMaxCheckIns)
                    ?? AgentWorkflowStallConfiguration.defaultMaxCheckIns,
                0
            ),
            AgentWorkflowStallConfiguration.maximumCheckIns
        )
        self.orbieShortcutRaw = preferences.string(Keys.orbieShortcut)
        self.yoloModeDefaultPluginIDs = Set(Self.loadCodable(from: preferences, key: Keys.yoloModeDefaultPluginIDs))
        self.debugModeEnabled = preferences.optionalBool(Keys.debugModeEnabled) ?? false
        self.experimentalAgentChatEnabled = preferences.optionalBool(Keys.experimentalAgentChatEnabled) ?? false
        self.fontName = preferences.string(Keys.fontName) ?? Defaults.fontName
        // Clamp on load so a persisted/synced value that predates these
        // bounds (or otherwise lands outside them) is corrected immediately
        // instead of lingering until the user touches the slider or ⌘+/⌘-.
        self.fontSize = min(
            max(preferences.optionalDouble(Keys.fontSize) ?? Defaults.fontSize, Self.minFontSize),
            Self.maxFontSize
        )
        self.scrollbackLines = preferences.optionalInt(Keys.scrollbackLines) ?? Defaults.scrollbackLines
        self.appearancePreset = preferences.string(Keys.appearancePreset).flatMap(AppearancePreset.init(rawValue:))
            ?? AppearancePreset.migrating(
                appearanceMode: preferences.string(Keys.appearanceMode).flatMap(AppearanceMode.init(rawValue:)),
                theme: preferences.string(Keys.theme).flatMap(TerminalTheme.init(rawValue:))
            )
        preferences.setString(appearancePreset.rawValue, Keys.appearancePreset)
        self.highlightSelectedSidebarSession = preferences.optionalBool(Keys.highlightSelectedSidebarSession)
            ?? Defaults.highlightSelectedSidebarSession
        self.openPanesWindowOnLaunch = preferences.optionalBool(Keys.openPanesWindowOnLaunch) ?? Defaults.openPanesWindowOnLaunch
        self.showStatusBar = preferences.optionalBool(Keys.showStatusBar) ?? Defaults.showStatusBar
        self.autoReconnect = preferences.optionalBool(Keys.autoReconnect) ?? Defaults.autoReconnect
        self.preventIdleSleep = preferences.optionalBool(Keys.preventIdleSleep) ?? Defaults.preventIdleSleep
        self.autoCopyOnSelect = preferences.optionalBool(Keys.autoCopyOnSelect) ?? Defaults.autoCopyOnSelect
        self.autoSyncAgentSessionTitle = preferences.optionalBool(Keys.autoSyncAgentSessionTitle) ?? Defaults.autoSyncAgentSessionTitle
        self.openClickedFileInNewTab = preferences.optionalBool(Keys.openClickedFileInNewTab) ?? Defaults.openClickedFileInNewTab
        self.alwaysOpenFilesInSplit = preferences.optionalBool(Keys.alwaysOpenFilesInSplit) ?? Defaults.alwaysOpenFilesInSplit
        self.showHiddenFilesByDefault = preferences.optionalBool(Keys.showHiddenFilesByDefault) ?? Defaults.showHiddenFilesByDefault
        self.browserLinkBehavior = BrowserLinkBehavior(
            rawValue: preferences.string(Keys.browserLinkBehavior) ?? ""
        ) ?? Defaults.browserLinkBehavior
        self.browserDomainRules = Self.loadCodable(from: preferences, key: Keys.browserDomainRules)
        self.alwaysOpenLinksInSplit = preferences.optionalBool(Keys.alwaysOpenLinksInSplit) ?? Defaults.alwaysOpenLinksInSplit
        self.openQuickForkInSplit = preferences.optionalBool(Keys.openQuickForkInSplit) ?? Defaults.openQuickForkInSplit
        self.reconnectDelay = preferences.optionalInt(Keys.reconnectDelay) ?? Defaults.reconnectDelay
        self.tmuxPath = preferences.string(Keys.tmuxPath) ?? Defaults.tmuxPath
        self.tmuxSocket = preferences.string(Keys.tmuxSocket) ?? Defaults.tmuxSocket
        self.terminalApp = TerminalApp(rawValue: preferences.string(Keys.terminalApp) ?? "") ?? Defaults.terminalApp
        self.customTerminalPath = preferences.string(Keys.customTerminalPath) ?? Defaults.customTerminalPath

        // Remote Access
        self.externalServerURL = preferences.string(Keys.externalServerURL) ?? Defaults.externalServerURL
        self.autoConnectToServer = preferences.optionalBool(Keys.autoConnectToServer) ?? Defaults.autoConnectToServer

        // Load paired devices and hosts
        self.pairedViewers = Self.loadCodable(from: preferences, key: Keys.pairedViewers)
        self.pairedHosts = Self.loadCodable(from: preferences, key: Keys.pairedHosts)
        if
            let data = preferences.data(Keys.remoteSessionOrderByHost),
            let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            self.remoteSessionOrderByHost = decoded.mapValues(RemoteRoomOrder.normalized)
        }

        // Generate device ID if not already set
        if let existingDeviceId = preferences.string(Keys.deviceId) {
            self.deviceId = existingDeviceId
        } else {
            let newDeviceId = UUID().uuidString
            self.deviceId = newDeviceId
            preferences.setString(newDeviceId, Keys.deviceId)
        }
        if
            let data = preferences.data(Keys.trialAlertsFired),
            let decoded = try? JSONDecoder().decode([String].self, from: data) {
            self.trialAlertsFired = decoded
        }
        if
            let data = preferences.data(Keys.egressGatewayPolicy),
            let decoded = try? JSONDecoder().decode(EgressGatewayPolicy.self, from: data) {
            self.egressGatewayPolicy = decoded
        }
        if
            let data = preferences.data(Keys.localEgressProxyConfigs),
            let decoded = try? JSONDecoder().decode([String: LocalEgressProxyConfig].self, from: data) {
            self.localEgressProxyConfigs = decoded
        }
        self.primaryRoomHostPairID = preferences.string(Keys.primaryRoomHostPairID)

        // Sidebar Layout
        self.sidebarFields = Self.loadSidebarFields(
            from: preferences,
            key: .sidebarFields,
            legacyDefault: [.customDescription, .projectName, .currentPath, .latestEvent],
            currentDefault: SidebarField.defaultFields
        )
        self.sidebarTerminalFields = Self.loadSidebarFields(
            from: preferences,
            key: .sidebarTerminalFields,
            legacyDefault: [.customDescription, .terminalTitle, .currentPath, .command],
            currentDefault: SidebarField.defaultTerminalFields
        )
        self.sidebarSortMode = SidebarSortMode(
            rawValue: preferences.string(Keys.sidebarSortMode) ?? ""
        ) ?? .statusPriority
        self.localSessionOrder = RemoteRoomOrder.normalized(Self.loadCodable(from: preferences, key: .localSessionOrder))
        self.sidebarGroupingMode = preferences.string(Keys.sidebarGroupingMode).flatMap(RoomGroupingMode.init(rawValue:))
        self.collapsedSidebarHostIDs = Set(Self.loadCodable(from: preferences, key: .collapsedSidebarHostIDs))
        self.isRecentRoomsSectionCollapsed = preferences.optionalBool(Keys.isRecentRoomsSectionCollapsed) ?? false
        self.recentRoomsRetention = RecentRoomsRetention(
            rawValue: preferences.string(Keys.recentRoomsRetention) ?? ""
        ) ?? .defaultValue
        self.roomVisitHistory = RoomVisitHistory.decoded(from: preferences.data(Keys.roomVisitHistory))

        // External Editors
        self.editors = Self.loadCodable(from: preferences, key: Keys.editors)
        self.hasSeededEditors = preferences.optionalBool(Keys.hasSeededEditors) ?? Defaults.hasSeededEditors

        // In-App Prompt Editor (Ctrl-G)
        self.editorOverrideMode = EditorOverrideMode(
            persistedValue: preferences.string(Keys.editorOverrideMode) ?? ""
        ) ?? Defaults.editorOverrideMode

        // Launch at Login
        self.workspaceRecoveryMode = WorkspaceRecoveryMode(rawValue: preferences.string(Keys.workspaceRecoveryMode) ?? "") ?? .layoutAndAgents
        self.launchAtLogin = preferences.optionalBool(Keys.launchAtLogin) ?? Defaults.launchAtLogin
        self.hasAskedAboutLaunchAtLogin = preferences.optionalBool(Keys.hasAskedAboutLaunchAtLogin) ?? Defaults.hasAskedAboutLaunchAtLogin
        self.askToHandleIPAFiles = preferences.optionalBool(Keys.askToHandleIPAFiles) ?? true
        self.hasShownFullDiskAccessPrompt = preferences.optionalBool(Keys.hasShownFullDiskAccessPrompt) ?? false
        self.operatorCLIEnabled = preferences.optionalBool(Keys.operatorCLIEnabled) ?? Defaults.operatorCLIEnabled
        self.swiftBuildQueueMaxParallel = Self.clampSwiftBuildQueueMaxParallel(
            preferences.optionalInt(Keys.swiftBuildQueueMaxParallel) ?? Defaults.swiftBuildQueueMaxParallel
        )
        self.swiftBuildQueueCompilerJobs = Self.clampSwiftBuildQueueCompilerJobs(
            preferences.optionalInt(Keys.swiftBuildQueueCompilerJobs) ?? Defaults.swiftBuildQueueCompilerJobs
        )
        self.quickPhrasePairingsLoaded = true
        updateQuickPhraseSyncPairings()
    }

    // MARK: - Terminal Font Size

    /// Inclusive bounds for ``fontSize``, enforced by every write path — the
    /// Settings slider, the ⌘+ / ⌘- menu commands, and the loader in `init` —
    /// so a persisted or synced value can't leave `fontSize` out of range.
    public static let minFontSize: Double = 8
    public static let maxFontSize: Double = 24

    /// Bumps the terminal font size up one point, clamped to ``maxFontSize``.
    /// Wired to the ⌘+ menu command; because `AppSettings` is `@Observable`,
    /// the change propagates live to every on-screen terminal.
    public func increaseFontSize() {
        fontSize = min(fontSize + 1, Self.maxFontSize)
    }

    /// Drops the terminal font size down one point, clamped to ``minFontSize``.
    /// Wired to the ⌘- menu command.
    public func decreaseFontSize() {
        fontSize = max(fontSize - 1, Self.minFontSize)
    }

    public func resetFontSize() {
        fontSize = Defaults.fontSize
    }

    // MARK: - Keys

    public enum Keys: String {
        case workflowRetryAgentTypes
        case workflowRetryRuleOverrides
        case workflowRetryLimits
        case workflowStallCheckInEnabled
        case workflowStallBackgroundMinutes
        case workflowStallGeneralMinutes
        case workflowStallMaxCheckIns
        case yoloModeDefaultPluginIDs
        case orbieShortcut
        case debugModeEnabled
        case workspaceRecoveryMode
        case fontName
        case fontSize
        case scrollbackLines
        case theme
        case highlightSelectedSidebarSession
        case appearanceMode
        case appearancePreset
        case experimentalAgentChatEnabled
        case openPanesWindowOnLaunch
        case showStatusBar
        case autoReconnect
        case preventIdleSleep = "preventSleepDuringSessions"
        case autoCopyOnSelect
        case autoSyncAgentSessionTitle
        case openClickedFileInNewTab
        case alwaysOpenFilesInSplit
        case showHiddenFilesByDefault
        case browserLinkBehavior
        case browserDomainRules
        case alwaysOpenLinksInSplit
        case openQuickForkInSplit
        case reconnectDelay
        case tmuxPath
        case tmuxSocket
        case terminalApp
        case customTerminalPath
        // Remote Access
        case externalServerURL
        case pairedViewers = "pairedDevices"
        case pairedHosts
        case remoteSessionOrderByHost
        case autoConnectToServer
        case deviceId
        case trialAlertsFired
        case egressGatewayPolicy
        case localEgressProxyConfigs
        case primaryRoomHostPairID
        // Sidebar Layout
        case sidebarFields
        case sidebarTerminalFields
        case sidebarSortMode
        case localSessionOrder
        case sidebarGroupingMode
        case collapsedSidebarHostIDs
        case isRecentRoomsSectionCollapsed
        case recentRoomsRetention
        case roomVisitHistory
        /// External Editors
        case editors
        case hasSeededEditors
        /// In-App Prompt Editor (Ctrl-G)
        case editorOverrideMode
        // Launch at Login
        case launchAtLogin
        case hasAskedAboutLaunchAtLogin
        case askToHandleIPAFiles
        case hasShownFullDiskAccessPrompt
        case operatorCLIEnabled
        case swiftBuildQueueMaxParallel
        case swiftBuildQueueCompilerJobs
    }

    // MARK: - Defaults

    private enum Defaults {
        package static let fontName = "SF Mono"
        // swiftlint:disable:next custom_no_number_decimals
        package static let fontSize = 12.0
        package static let scrollbackLines = TerminalScrollbackPolicy.defaultLineLimit
        package static let highlightSelectedSidebarSession = false
        package static let openPanesWindowOnLaunch = true
        package static let showStatusBar = true
        package static let autoReconnect = true
        package static let preventIdleSleep = true
        package static let autoCopyOnSelect = true
        package static let autoSyncAgentSessionTitle = true
        package static let openClickedFileInNewTab = true
        package static let alwaysOpenFilesInSplit = false
        package static let showHiddenFilesByDefault = FileOpeningPreferences.defaultShowHiddenFiles
        package static let browserLinkBehavior = BrowserLinkBehavior.ask
        package static let alwaysOpenLinksInSplit = false
        package static let openQuickForkInSplit = false
        package static let reconnectDelay = 2
        package static let tmuxPath = "/opt/homebrew/bin/tmux"
        package static let tmuxSocket = ""
        package static let terminalApp = TerminalApp.terminalApp
        package static let customTerminalPath = ""
        // Remote Access
        package static let externalServerURL = ""
        package static let autoConnectToServer = false
        package static let trialAlertsFired: [String] = []
        /// External Editors
        package static let hasSeededEditors = false
        /// In-App Prompt Editor (Ctrl-G)
        package static let editorOverrideMode = EditorOverrideMode.ask
        // Launch at Login
        package static let launchAtLogin = false
        package static let hasAskedAboutLaunchAtLogin = false
        package static let operatorCLIEnabled = true
        package static let swiftBuildQueueMaxParallel = 1
        package static let swiftBuildQueueCompilerJobs = 0
    }

    // MARK: - Computed Properties

    /// Whether at least one viewer is paired
    public var isPaired: Bool {
        !pairedViewers.isEmpty
    }

    /// Whether at least one remote host is paired
    public var hasRemoteHosts: Bool {
        !pairedHosts.isEmpty
    }

    // MARK: - Codable Storage

    private static func loadCodable<T: Decodable>(from preferences: PreferencesService, key: Keys) -> [T] {
        guard let data = preferences.data(key) else {
            return []
        }
        return (try? JSONDecoder().decode([T].self, from: data)) ?? []
    }

    /// Upgrades only the exact pre-2.8 default preset. A user-created layout,
    /// including one that intentionally omits the session name, is preserved.
    private static func loadSidebarFields(
        from preferences: PreferencesService,
        key: Keys,
        legacyDefault: [SidebarField],
        currentDefault: [SidebarField]
    ) -> [SidebarField] {
        let stored: [SidebarField] = loadCodable(from: preferences, key: key)
        guard !stored.isEmpty else { return currentDefault }
        guard stored == legacyDefault else { return stored }

        if let data = try? JSONEncoder().encode(currentDefault) {
            preferences.setData(data, key.rawValue)
        }
        return currentDefault
    }

    private func savePairedViewers() {
        guard let data = try? JSONEncoder().encode(pairedViewers) else {
            return
        }
        preferences.setData(data, Keys.pairedViewers)
    }

    private func savePairedHosts() {
        guard let data = try? JSONEncoder().encode(pairedHosts) else {
            return
        }
        preferences.setData(data, Keys.pairedHosts)
    }

    private func saveRemoteSessionOrder() {
        guard let data = try? JSONEncoder().encode(remoteSessionOrderByHost) else {
            return
        }
        preferences.setData(data, Keys.remoteSessionOrderByHost)
    }

    private func saveSidebarFields() {
        guard let data = try? JSONEncoder().encode(sidebarFields) else {
            return
        }
        preferences.setData(data, Keys.sidebarFields)
    }

    private func saveEditors() {
        guard let data = try? JSONEncoder().encode(editors) else {
            return
        }
        preferences.setData(data, Keys.editors)
    }

    private func saveSidebarTerminalFields() {
        guard let data = try? JSONEncoder().encode(sidebarTerminalFields) else {
            return
        }
        preferences.setData(data, Keys.sidebarTerminalFields)
    }

    private func saveBrowserDomainRules() {
        guard let data = try? JSONEncoder().encode(browserDomainRules) else {
            return
        }
        preferences.setData(data, Keys.browserDomainRules)
    }

    // MARK: - Browser Domain Rule Management

    /// Returns the per-domain behavior for `url` if one exists.
    ///
    /// Host matching is case-insensitive and uses the URL's host verbatim — no
    /// suffix matching, so a rule for `example.com` does not cover
    /// `sub.example.com`. When the URL carries an explicit port the lookup key
    /// is `host:port`, so a rule for `example.com:8080` matches only that
    /// host+port combination and a port-less rule for `example.com` matches
    /// only URLs without an explicit port.
    public func browserBehavior(for url: URL) -> BrowserLinkBehavior? {
        guard let host = url.host?.lowercased() else { return nil }
        let key = url.port.map { "\(host):\($0)" } ?? host
        return browserDomainRules.first(where: { $0.domain == key })?.behavior
    }

    package func effectiveBrowserBehavior(for url: URL, override: BrowserLinkBehavior? = nil) -> BrowserLinkBehavior {
        override ?? browserBehavior(for: url) ?? browserLinkBehavior
    }

    /// Sets the behavior for `domain`, replacing any existing rule for the
    /// same (case-insensitively normalized) host.
    public func setBrowserBehavior(_ behavior: BrowserLinkBehavior, for domain: String) {
        let normalized = domain.lowercased()
        guard !normalized.isEmpty else { return }
        if let index = browserDomainRules.firstIndex(where: { $0.domain == normalized }) {
            browserDomainRules[index].behavior = behavior
        } else {
            browserDomainRules.append(BrowserDomainRule(domain: normalized, behavior: behavior))
        }
    }

    /// Updates a rule's behavior in place, looked up by `id`. No-op if not
    /// found.
    public func updateBrowserDomainRule(id: UUID, behavior: BrowserLinkBehavior) {
        if let index = browserDomainRules.firstIndex(where: { $0.id == id }) {
            browserDomainRules[index].behavior = behavior
        }
    }

    /// Removes a per-domain rule by id.
    public func removeBrowserDomainRule(id: UUID) {
        browserDomainRules.removeAll { $0.id == id }
    }

    // MARK: - Pairing Management

    private func updateQuickPhraseSyncPairings() {
        // @Observable's generated setters can run didSet during initialization.
        // Never migrate against the viewer list before the host list is loaded.
        guard quickPhrasePairingsLoaded else { return }
        quickPhrases.updateSyncPairings(
            pairedViewers.map { .init(pairID: $0.id, name: $0.displayName, publicKey: $0.partnerPublicKey) }
                + pairedHosts.map { .init(pairID: $0.id, name: $0.displayName, publicKey: $0.partnerPublicKey) }
        )
    }

    /// Add a new paired viewer
    public func addPairing(_ viewer: PairedViewer) {
        if let index = pairedViewers.firstIndex(where: { $0.id == viewer.id }) {
            pairedViewers[index] = viewer
        } else {
            pairedViewers.append(viewer)
        }
    }

    /// Remove a paired viewer by ID
    public func removePairing(id: String) {
        pairedViewers.removeAll { $0.id == id }
    }

    /// Get a paired viewer by ID
    public func getPairing(id: String) -> PairedViewer? {
        pairedViewers.first { $0.id == id }
    }

    /// Update a paired viewer (e.g., custom name or partner key)
    public func updatePairing(_ viewer: PairedViewer) {
        if let index = pairedViewers.firstIndex(where: { $0.id == viewer.id }) {
            pairedViewers[index] = viewer
        }
    }

    package func recordStableAgentNotifications(_ supported: Bool, pairID: String, publicKey: String, keyID: String) {
        guard
            var viewer = getPairing(id: pairID),
            viewer.partnerPublicKey == publicKey, viewer.partnerPublicKeyId == keyID,
            viewer.supportsStableAgentNotifications != supported else { return }
        viewer.supportsStableAgentNotifications = supported
        updatePairing(viewer)
    }

    package func recordEgressClientCapability(_ supported: Bool, pairID: String, publicKey: String, keyID: String) {
        guard
            var viewer = getPairing(id: pairID),
            viewer.partnerPublicKey == publicKey, viewer.partnerPublicKeyId == keyID
        else { return }
        let shouldRevoke = !supported && viewer.egressAuthorization != nil
        guard viewer.supportsEgressClient != supported || shouldRevoke else { return }
        viewer.supportsEgressClient = supported
        if shouldRevoke {
            viewer.egressAuthorization = nil
        }
        updatePairing(viewer)
    }

    /// Clear all pairings
    public func clearAllPairings() {
        pairedViewers = []
    }

    // MARK: - Host Pairing Management

    /// Add a new paired host (remote host to view)
    public func addHostPairing(_ host: PairedHost) {
        if let index = pairedHosts.firstIndex(where: { $0.id == host.id }) {
            pairedHosts[index] = host
        } else {
            pairedHosts.append(host)
        }
    }

    /// Remove a paired host by ID
    public func removeHostPairing(id: String) {
        pairedHosts.removeAll { $0.id == id }
        localEgressProxyConfigs.removeValue(forKey: id)
        remoteSessionOrderByHost.removeValue(forKey: id)
        collapsedSidebarHostIDs.remove(id)
        roomVisitHistory.removeHost(.remote(hostID: id))
    }

    /// Updates public-key-bound egress authorization for a paired viewer.
    /// Returns `false` if the viewer does not exist or is ineligible (unconfirmed legacy / review invitation).
    /// Revoking (`authorized == false`) clears only `egressAuthorization` and preserves any confirmed legacy origin.
    @discardableResult
    public func setViewerEgressAuthorized(_ authorized: Bool, for viewerID: String) -> Bool {
        guard var viewer = getPairing(id: viewerID) else { return false }
        if authorized {
            guard viewer.isEligibleForEgressAuthorization else { return false }
            viewer.egressAuthorization = ViewerEgressAuthorization(
                partnerPublicKey: viewer.partnerPublicKey,
                partnerPublicKeyId: viewer.partnerPublicKeyId
            )
        } else {
            viewer.egressAuthorization = nil
        }
        updatePairing(viewer)
        return true
    }

    /// Updates public-key-bound cross-Host Room Workflow delegation authorization
    /// for a paired viewer. Returns `false` if the viewer is missing or ineligible.
    @discardableResult
    public func setViewerRoomWorkflowAuthorization(
        allowsAllRooms: Bool,
        allowedRoomIDs: Set<UUID> = [],
        for viewerID: String
    ) -> Bool {
        guard var viewer = getPairing(id: viewerID) else { return false }
        if !allowsAllRooms, allowedRoomIDs.isEmpty {
            viewer.roomWorkflowAuthorization = nil
            updatePairing(viewer)
            return true
        }
        guard viewer.isEligibleForRoomWorkflowAuthorization else { return false }
        viewer.roomWorkflowAuthorization = ViewerRoomWorkflowAuthorization(
            partnerPublicKey: viewer.partnerPublicKey,
            partnerPublicKeyId: viewer.partnerPublicKeyId,
            allowsAllRooms: allowsAllRooms,
            allowedRoomIDs: allowedRoomIDs
        )
        updatePairing(viewer)
        return true
    }

    /// Revokes cross-Host Room Workflow delegation authorization for a paired viewer.
    @discardableResult
    public func revokeViewerRoomWorkflowAuthorization(for viewerID: String) -> Bool {
        guard var viewer = getPairing(id: viewerID) else { return false }
        viewer.roomWorkflowAuthorization = nil
        updatePairing(viewer)
        return true
    }

    /// Authoritative live check for whether a paired viewer is currently allowed to
    /// orchestrate delegated cross-Host Room Workflows on this Host.
    public func isViewerRoomWorkflowAuthorized(
        pairID: String,
        roomID: UUID,
        livePublicKey: String,
        liveKeyID: String
    ) -> Bool {
        guard let viewer = getPairing(id: pairID) else { return false }
        return viewer.isRoomWorkflowAuthorized(
            for: roomID,
            livePublicKey: livePublicKey,
            liveKeyID: liveKeyID
        )
    }

    /// Atomically verifies an immutable legacy-pairing confirmation snapshot against both
    /// stored pairing state and the viewer's current live authenticated handshake, then
    /// records both `legacyPairingConfirmation` and `egressAuthorization` bound to that key.
    @discardableResult
    public func confirmLegacyPairingAndAuthorizeEgress(
        _ request: LegacyPairingConfirmationRequest,
        liveState: LiveEgressClientState
    ) -> LegacyEgressUpgradeResult {
        guard var viewer = getPairing(id: request.viewerID) else {
            return .rejected(.pairingNotFound)
        }
        guard viewer.pairingOrigin == nil else {
            return .rejected(.notEligible)
        }
        guard
            !request.partnerPublicKey.isEmpty,
            !request.partnerPublicKeyId.isEmpty,
            !viewer.partnerPublicKey.isEmpty,
            !viewer.partnerPublicKeyId.isEmpty
        else {
            return .rejected(.notEligible)
        }
        guard
            viewer.partnerPublicKey == request.partnerPublicKey,
            viewer.partnerPublicKeyId == request.partnerPublicKeyId
        else {
            return .rejected(.keyChanged)
        }
        switch liveState {
        case .disconnected:
            return .rejected(.peerNotConnected)
        case let .connected(liveKey, liveKeyID, supportsEgressClient, liveEpoch):
            guard liveKey == request.partnerPublicKey, liveKeyID == request.partnerPublicKeyId else {
                return .rejected(.keyChanged)
            }
            guard liveEpoch == request.connectionEpoch else {
                return .rejected(.sessionChanged)
            }
            guard supportsEgressClient, viewer.supportsEgressClient == true else {
                return .rejected(.peerCapabilityUnavailable)
            }
        }
        viewer.legacyPairingConfirmation = LegacyPairingConfirmation(
            partnerPublicKey: viewer.partnerPublicKey,
            partnerPublicKeyId: viewer.partnerPublicKeyId
        )
        viewer.egressAuthorization = ViewerEgressAuthorization(
            partnerPublicKey: viewer.partnerPublicKey,
            partnerPublicKeyId: viewer.partnerPublicKeyId
        )
        updatePairing(viewer)
        return .authorized
    }

    public func localEgressProxyConfig(for hostID: String) -> LocalEgressProxyConfig? {
        localEgressProxyConfigs[hostID]
    }

    public func setLocalEgressProxyConfig(_ config: LocalEgressProxyConfig, for hostID: String) {
        localEgressProxyConfigs[hostID] = config
    }

    public func suggestedLocalEgressPort(for hostID: String) -> UInt16 {
        if
            let existing = localEgressProxyConfigs[hostID]?.port,
            existing >= 1_024,
            conflictingLocalEgressHostID(forPort: existing, excluding: hostID) == nil {
            return existing
        }
        let used = Set(localEgressProxyConfigs.compactMap { id, config in
            id == hostID ? nil : config.port
        })
        var candidate = Int(EgressLimits.defaultLocalProxyStartPort)
        while candidate <= Int(UInt16.max) {
            if !used.contains(UInt16(candidate)) {
                return UInt16(candidate)
            }
            candidate += 1
        }
        return EgressLimits.defaultLocalProxyStartPort
    }

    public func conflictingLocalEgressHostID(forPort port: UInt16, excluding hostID: String) -> String? {
        localEgressProxyConfigs.first { id, config in
            id != hostID && config.enabled && config.port == port
        }?.key
    }

    /// Get a paired host by ID
    public func getHostPairing(id: String) -> PairedHost? {
        pairedHosts.first { $0.id == id }
    }

    /// Update a paired host (e.g., custom name or partner key)
    public func updateHostPairing(_ host: PairedHost) {
        if let index = pairedHosts.firstIndex(where: { $0.id == host.id }) {
            pairedHosts[index] = host
        }
    }

    public func moveHostPairing(sourceID: String, targetID: String) {
        pairedHosts = RemoteHostOrder.moving(
            pairedHosts,
            sourceID: sourceID,
            targetID: targetID,
            id: \.id
        )
    }

    /// Clear all host pairings
    public func clearAllHostPairings() {
        let removedIDs = Set(pairedHosts.map(\.id))
        pairedHosts = []
        remoteSessionOrderByHost = [:]
        collapsedSidebarHostIDs.subtract(removedIDs)
        for id in removedIDs {
            roomVisitHistory.removeHost(.remote(hostID: id))
        }
    }

    public func isSidebarHostExpanded(_ hostID: String) -> Bool {
        !collapsedSidebarHostIDs.contains(hostID)
    }

    public func toggleSidebarHostExpanded(_ hostID: String) {
        if collapsedSidebarHostIDs.contains(hostID) {
            collapsedSidebarHostIDs.remove(hostID)
        } else {
            collapsedSidebarHostIDs.insert(hostID)
        }
    }

    public func expandAllSidebarHosts() {
        collapsedSidebarHostIDs = []
    }

    public func collapseAllSidebarHosts() {
        collapsedSidebarHostIDs = Set(["local"] + pairedHosts.map(\.id))
    }

    public func recordRoomVisit(host: RoomHostKey, sessionName: String, at now: Date = Date()) {
        roomVisitHistory.record(host: host, sessionName: sessionName, at: now)
    }

    public func lastVisitedRoom(host: RoomHostKey, sessionName: String) -> Date? {
        roomVisitHistory.lastVisited(host: host, sessionName: sessionName)
    }

    public func remoteSessionOrder(for hostId: String) -> [String] {
        remoteSessionOrderByHost[hostId] ?? []
    }

    public func setLocalSessionOrder(_ sessionNames: [String]) {
        let normalized = RemoteRoomOrder.normalized(sessionNames)
        guard normalized != localSessionOrder else { return }
        localSessionOrder = normalized
    }

    package func reconcileLocalRoomOrder(
        previousPaneStates: [String: PaneState],
        panes: [PaneInfo],
        previousResourceSessionNames: Set<String> = [],
        resourceSessionNames: Set<String> = []
    ) {
        let oldPaneIDs = Dictionary(grouping: previousPaneStates.values.filter { !$0.sessionName.isEmpty }, by: \.sessionName)
            .mapValues { Set($0.map(\.paneId)) }
        // An empty, uninitialized room snapshot must not erase the saved rank on launch.
        guard !panes.isEmpty || !oldPaneIDs.isEmpty || !resourceSessionNames.isEmpty || !previousResourceSessionNames.isEmpty else {
            return
        }
        let newPaneIDs = Dictionary(grouping: panes, by: \.sessionName)
            .mapValues { Set($0.map(\.paneId)) }
        let renames = RoomRenameMapping.detectNames(from: oldPaneIDs, to: newPaneIDs)
        for rename in renames {
            roomVisitHistory.rename(host: .local, from: rename.oldName, to: rename.newName)
        }
        guard !localSessionOrder.isEmpty else { return }
        var order = localSessionOrder
        for rename in renames {
            order = RemoteRoomOrder.replacing(rename.oldName, with: rename.newName, in: order)
        }
        let renamedOldNames = Set(renames.map(\.oldName))
        let liveSessionNames = Set(newPaneIDs.keys)
            .union(resourceSessionNames.subtracting(renamedOldNames))
            .union(pendingRecoverySessionNames)
            .sorted()
        setLocalSessionOrder(RemoteRoomOrder.applying(order, to: liveSessionNames, sessionName: { $0 }))
    }

    @ObservationIgnored package var pendingRecoverySessionNames: Set<String> = []

    public func setRemoteSessionOrder(_ sessionNames: [String], for hostId: String) {
        let normalized = RemoteRoomOrder.normalized(sessionNames)
        guard normalized != remoteSessionOrder(for: hostId) else { return }
        if normalized.isEmpty {
            remoteSessionOrderByHost.removeValue(forKey: hostId)
        } else {
            remoteSessionOrderByHost[hostId] = normalized
        }
    }

    public func replaceRemoteRoomName(_ oldName: String, with newName: String, for hostId: String) {
        roomVisitHistory.rename(host: .remote(hostID: hostId), from: oldName, to: newName)
        guard let current = remoteSessionOrderByHost[hostId] else { return }
        setRemoteSessionOrder(
            RemoteRoomOrder.replacing(oldName, with: newName, in: current),
            for: hostId
        )
    }

    /// Check if any paired hosts have duplicate names (for disambiguation)
    public func hasDuplicateHostName(for host: PairedHost) -> Bool {
        let matchingNames = pairedHosts.filter {
            $0.hostName == host.hostName && $0.id != host.id
        }
        return !matchingNames.isEmpty
    }

    // MARK: - Editor Management

    /// Adds an editor to the list. Returns the added editor.
    @discardableResult
    public func addEditor(_ editor: EditorConfiguration) -> EditorConfiguration {
        editors.append(editor)
        return editor
    }

    /// Removes an editor by its identifier.
    public func removeEditor(id: UUID) {
        editors.removeAll { $0.id == id }
    }

    /// Updates an existing editor in place. Looked up by `id`; no-op if not found.
    public func updateEditor(_ editor: EditorConfiguration) {
        if let index = editors.firstIndex(where: { $0.id == editor.id }) {
            editors[index] = editor
        }
    }

    /// On first launch (or when the user explicitly hasn't seeded yet), populate
    /// `editors` with the editors that are currently installed on the host.
    /// Subsequent calls are no-ops because `hasSeededEditors` is set to true.
    ///
    /// Async because the live `detectInstalledKnownEditors` runs Launch
    /// Services lookups off the MainActor.
    public func seedEditorsIfEmpty(using client: EditorClient) async {
        guard !hasSeededEditors else { return }
        if editors.isEmpty {
            editors = await client.detectInstalledKnownEditors()
        }
        hasSeededEditors = true
    }

    // MARK: - Login Item Management

    /// Whether the app is currently registered as a login item.
    ///
    /// Queries the system on each access — not reactive via Observation.
    /// Read this in `onAppear` rather than relying on it for reactive updates.
    public var isLoginItemEnabled: Bool {
        loginItemService.isEnabled()
    }

    /// Enables or disables the app as a login item.
    public func setLoginItemEnabled(_ enabled: Bool) throws {
        try loginItemService.setEnabled(enabled)
        launchAtLogin = enabled
    }
}

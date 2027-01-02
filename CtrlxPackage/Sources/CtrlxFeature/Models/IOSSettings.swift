#if os(iOS)
    import CtrlxCommon
    import CtrlxEncryption
    import Dependencies
    import Foundation
    import SwiftUI
    import UIKit

    // MARK: - PreferencesService + AppSettings.Keys

    extension PreferencesService {
        func string(_ key: IOSSettings.Keys) -> String? {
            string(key.rawValue)
        }

        func setString(_ value: String?, _ key: IOSSettings.Keys) {
            setString(value, key.rawValue)
        }

        func optionalBool(_ key: IOSSettings.Keys) -> Bool? {
            optionalBool(key.rawValue)
        }

        func setBool(_ value: Bool, _ key: IOSSettings.Keys) {
            setBool(value, key.rawValue)
        }

        func optionalInt(_ key: IOSSettings.Keys) -> Int? {
            optionalInt(key.rawValue)
        }

        func setInt(_ value: Int, _ key: IOSSettings.Keys) {
            setInt(value, key.rawValue)
        }

        func optionalDouble(_ key: IOSSettings.Keys) -> Double? {
            optionalDouble(key.rawValue)
        }

        func setDouble(_ value: Double, _ key: IOSSettings.Keys) {
            setDouble(value, key.rawValue)
        }

        func data(_ key: IOSSettings.Keys) -> Data? {
            data(key.rawValue)
        }

        func setData(_ value: Data?, _ key: IOSSettings.Keys) {
            setData(value, key.rawValue)
        }
    }

    /// Settings for the Ctrlx iOS app with UserDefaults persistence.
    @Observable
    @MainActor
    final public class IOSSettings {
        // MARK: - UserDefaults Keys

        public enum Keys: String {
            case debugModeEnabled
            case deviceId
            case customDeviceName
            case pairedHosts
            case remoteSessionOrderByHost
            case externalServerURL
            case autoReconnect
            case appearanceMode
            case experimentalAgentChatEnabled
            case terminalTheme
            case terminalFontName
            case terminalFontSize
            case showTerminalKeyboardOnEntry
            case confirmImageUploads
            case agentQuickInputEnabled
            case newRoomName = "newSessionName"
            case newSessionAutoFit
            case newSessionWidth
            case newSessionHeight
            case roomGroupingMode
            case expandedHostIDs
            case collapsedByHostIDs
            case isRecentRoomsSectionCollapsed
            case recentRoomsRetention
            case roomVisitHistory
            case agentVisitHistory
            case primaryRoomHostPairID
        }

        // MARK: - Dependencies

        /// Preferences service for persistent storage
        @ObservationIgnored
        @Dependency(PreferencesService.self) private var preferences

        // MARK: - Properties

        /// App-wide diagnostics, stored locally on this device.
        public var debugModeEnabled = false {
            didSet { preferences.setBool(debugModeEnabled, Keys.debugModeEnabled) }
        }

        /// Device-local phrase library, independent of sessions and agent plugins.
        let quickPhrases = QuickPhraseStore()
        let customButtons = TerminalCustomButtonStore()
        @ObservationIgnored private var quickPhrasePairingsLoaded = false

        /// Unique device identifier (generated once and persisted)
        public var deviceId = "" {
            didSet { preferences.setString(deviceId, Keys.deviceId) }
        }

        /// User-set device name override. When `nil` or empty after trimming,
        /// `deviceName` falls back to the system's `UIDevice.current.name`.
        public var customDeviceName: String? {
            didSet { preferences.setString(customDeviceName, Keys.customDeviceName) }
        }

        /// All paired host servers
        public private(set) var pairedHosts: [PairedHost] = [] {
            didSet {
                savePairedHosts()
                updateQuickPhraseSyncPairings()
            }
        }

        /// Designated Primary Mac Host pair ID for unified Rooms in self-hosted `open` Relay mode.
        public var primaryRoomHostPairID: String? {
            didSet { preferences.setString(primaryRoomHostPairID, Keys.primaryRoomHostPairID) }
        }

        /// Viewer-local session order, isolated by remote host pair ID.
        public private(set) var remoteSessionOrderByHost: [String: [String]] = [:] {
            didSet { saveRemoteSessionOrder() }
        }

        /// External relay server URL
        public var externalServerURL = "" {
            didSet { preferences.setString(externalServerURL, Keys.externalServerURL) }
        }

        /// Whether to automatically reconnect on app launch
        public var autoReconnect = false {
            didSet { preferences.setBool(autoReconnect, Keys.autoReconnect) }
        }

        /// App appearance (System / Light / Dark). Drives
        /// `.preferredColorScheme(_:)` on the iOS root view.
        public var appearanceMode: AppearanceMode = .system {
            didSet { preferences.setString(appearanceMode.rawValue, Keys.appearanceMode) }
        }

        public var experimentalAgentChatEnabled = false {
            didSet { preferences.setBool(experimentalAgentChatEnabled, Keys.experimentalAgentChatEnabled) }
        }

        public var terminalTheme: TerminalTheme = .defaultDark {
            didSet { preferences.setString(terminalTheme.rawValue, Keys.terminalTheme) }
        }

        /// Font name for terminal snapshot display
        public var terminalFontName = "Menlo" {
            didSet { preferences.setString(terminalFontName, Keys.terminalFontName) }
        }

        /// Font size for terminal snapshot display
        public var terminalFontSize: Double = 10 {
            didSet { preferences.setDouble(terminalFontSize, Keys.terminalFontSize) }
        }

        /// Whether a newly opened terminal session starts with keyboard input active.
        public var showTerminalKeyboardOnEntry = false {
            didSet { preferences.setBool(showTerminalKeyboardOnEntry, Keys.showTerminalKeyboardOnEntry) }
        }

        public var confirmImageUploads = false {
            didSet { preferences.setBool(confirmImageUploads, Keys.confirmImageUploads) }
        }

        /// Whether agent panes use the optional response field above the terminal.
        /// When disabled, the keyboard remains a separate, explicit user action.
        public var agentQuickInputEnabled = false {
            didSet { preferences.setBool(agentQuickInputEnabled, Keys.agentQuickInputEnabled) }
        }

        public let voiceCorrection = VoiceCorrectionSettings()

        /// Base name for new tmux sessions created from iOS
        public var newRoomName = NewRoomName.defaultValue {
            didSet { preferences.setString(newRoomName, Keys.newRoomName) }
        }

        /// Fit newly created sessions once after their terminal viewport is measured.
        public var newSessionAutoFit = true {
            didSet { preferences.setBool(newSessionAutoFit, Keys.newSessionAutoFit) }
        }

        /// Manual width (columns) for new tmux sessions
        public var newSessionWidth = 120 {
            didSet { preferences.setInt(newSessionWidth, Keys.newSessionWidth) }
        }

        /// Manual height (rows) for new tmux sessions
        public var newSessionHeight = 40 {
            didSet { preferences.setInt(newSessionHeight, Keys.newSessionHeight) }
        }

        /// Rooms list grouping mode (`activityFirst` default; `byHost` classic).
        public var roomGroupingMode: RoomGroupingMode = .activityFirst {
            didSet { preferences.setString(roomGroupingMode.rawValue, Keys.roomGroupingMode) }
        }

        /// Expanded Host IDs in multi-host `activityFirst` mode (empty = all collapsed by default).
        public private(set) var expandedHostIDs: Set<String> = [] {
            didSet { saveStringSet(expandedHostIDs, for: Keys.expandedHostIDs) }
        }

        /// Collapsed Host IDs in `byHost` mode (empty = all expanded by default).
        public private(set) var collapsedByHostIDs: Set<String> = [] {
            didSet { saveStringSet(collapsedByHostIDs, for: Keys.collapsedByHostIDs) }
        }

        /// Whether the collapsible Recent section is collapsed on this device.
        public var isRecentRoomsSectionCollapsed = false {
            didSet { preferences.setBool(isRecentRoomsSectionCollapsed, Keys.isRecentRoomsSectionCollapsed) }
        }

        /// How long inactive rooms stay in the Recent section on this device.
        public var recentRoomsRetention: RecentRoomsRetention = .defaultValue {
            didSet { preferences.setString(recentRoomsRetention.rawValue, Keys.recentRoomsRetention) }
        }

        /// Device-local visit timestamps used for anti-jitter in the Recent section.
        public private(set) var roomVisitHistory = RoomVisitHistory() {
            didSet { preferences.setData(roomVisitHistory.encoded(), Keys.roomVisitHistory) }
        }

        /// Device-local per-Agent visit timestamps keyed by durable `AgentID`
        /// (`hostID::paneID`), combined with Host per-pane interaction/activity
        /// timestamps when choosing the most recently visited Agent on entry.
        public private(set) var agentVisitHistory = AgentVisitHistory() {
            didSet { preferences.setData(agentVisitHistory.encoded(), Keys.agentVisitHistory) }
        }

        // MARK: - Computed Properties

        /// Whether at least one host is paired
        public var isPaired: Bool {
            !pairedHosts.isEmpty
        }

        /// The system device name (e.g. "iPhone"). Used as the default when the
        /// user has not provided a custom name.
        public var systemDeviceName: String {
            UIDevice.current.name
        }

        /// The display name for this iOS device. Returns the user's custom name
        /// when set, otherwise falls back to `systemDeviceName`.
        public var deviceName: String {
            let trimmed = customDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty {
                return trimmed
            }
            return systemDeviceName
        }

        // MARK: - Initialization

        /// Create a single instance at the app root and propagate via `.environment()`.
        /// Multiple instances share the same UserDefaults backing store but maintain
        /// independent `@Observable` state — mutations on one instance will not
        /// trigger observation updates on another.
        public init() {
            self.debugModeEnabled = preferences.optionalBool(Keys.debugModeEnabled) ?? false
            // Load or generate device ID
            if let savedDeviceId = preferences.string(Keys.deviceId) {
                self.deviceId = savedDeviceId
            } else {
                let newDeviceId = UUID().uuidString
                preferences.setString(newDeviceId, Keys.deviceId)
                self.deviceId = newDeviceId
            }

            // Load custom device name (nil falls back to UIDevice.current.name)
            self.customDeviceName = preferences.string(Keys.customDeviceName)

            // Load settings
            self.externalServerURL = preferences.string(Keys.externalServerURL) ?? ""
            self.autoReconnect = preferences.optionalBool(Keys.autoReconnect) ?? false
            self.appearanceMode = AppearanceMode(rawValue: preferences.string(Keys.appearanceMode) ?? "") ?? .system
            self.experimentalAgentChatEnabled = preferences.optionalBool(Keys.experimentalAgentChatEnabled) ?? false

            // Terminal settings with iOS-appropriate defaults
            self.terminalTheme = TerminalTheme(rawValue: preferences.string(Keys.terminalTheme) ?? "") ?? .defaultDark
            self.terminalFontName = preferences.string(Keys.terminalFontName) ?? "Menlo"
            self.terminalFontSize = preferences.optionalDouble(Keys.terminalFontSize) ?? 10
            self.showTerminalKeyboardOnEntry = preferences.optionalBool(Keys.showTerminalKeyboardOnEntry) ?? false
            self.confirmImageUploads = preferences.optionalBool(Keys.confirmImageUploads) ?? false
            self.agentQuickInputEnabled = preferences.optionalBool(Keys.agentQuickInputEnabled) ?? false
            // New session settings
            self.newRoomName = NewRoomName.load(from: preferences, forKey: Keys.newRoomName.rawValue)
            self.newSessionWidth = preferences.optionalInt(Keys.newSessionWidth) ?? 120
            self.newSessionHeight = preferences.optionalInt(Keys.newSessionHeight) ?? 40
            let savedAutoFit = preferences.optionalBool(Keys.newSessionAutoFit)
            self.newSessionAutoFit = NewRoomSizing.automaticFit(
                savedPreference: savedAutoFit, width: newSessionWidth, height: newSessionHeight
            )
            if savedAutoFit == nil {
                // Preserve intentional legacy fixed sizes, then persist the mode
                // so later edits to those dimensions do not change it on launch.
                preferences.setBool(newSessionAutoFit, Keys.newSessionAutoFit)
            }

            // Load paired hosts
            self.pairedHosts = loadPairedHosts()
            self.primaryRoomHostPairID = preferences.string(Keys.primaryRoomHostPairID)
            self.remoteSessionOrderByHost = loadRemoteSessionOrder()
            self.roomGroupingMode = RoomGroupingMode(rawValue: preferences.string(Keys.roomGroupingMode) ?? "") ?? .activityFirst
            self.expandedHostIDs = loadStringSet(for: Keys.expandedHostIDs)
            self.collapsedByHostIDs = loadStringSet(for: Keys.collapsedByHostIDs)
            self.isRecentRoomsSectionCollapsed = preferences.optionalBool(Keys.isRecentRoomsSectionCollapsed) ?? false
            self.recentRoomsRetention = RecentRoomsRetention(
                rawValue: preferences.string(Keys.recentRoomsRetention) ?? ""
            ) ?? .defaultValue
            self.roomVisitHistory = RoomVisitHistory.decoded(from: preferences.data(Keys.roomVisitHistory))
            self.agentVisitHistory = AgentVisitHistory.decoded(
                from: preferences.data(Keys.agentVisitHistory),
                relativeTo: Date()
            )

            // didSet doesn't fire during init, so refresh the App Group mirror
            // explicitly so the Notification Service Extension can label
            // notifications even if the user hasn't changed pairings since
            // upgrading.
            mirrorHostNamesToAppGroup()
            self.quickPhrasePairingsLoaded = true
            updateQuickPhraseSyncPairings()
        }

        // MARK: - Paired Hosts Storage

        private func updateQuickPhraseSyncPairings() {
            guard quickPhrasePairingsLoaded else { return }
            quickPhrases.updateSyncPairings(
                pairedHosts.map { .init(pairID: $0.id, name: $0.displayName, publicKey: $0.partnerPublicKey) }
            )
        }

        private func loadPairedHosts() -> [PairedHost] {
            guard let data = preferences.data(Keys.pairedHosts) else {
                return []
            }

            do {
                return try JSONDecoder().decode([PairedHost].self, from: data)
            } catch {
                // Corrupted data, start fresh
                return []
            }
        }

        private func savePairedHosts() {
            guard let data = try? JSONEncoder().encode(pairedHosts) else {
                return
            }
            preferences.setData(data, Keys.pairedHosts)
            mirrorHostNamesToAppGroup()
        }

        private func loadRemoteSessionOrder() -> [String: [String]] {
            guard
                let data = preferences.data(Keys.remoteSessionOrderByHost),
                let decoded = try? JSONDecoder().decode([String: [String]].self, from: data)
            else {
                return [:]
            }
            return decoded.mapValues(RemoteRoomOrder.normalized)
        }

        private func saveRemoteSessionOrder() {
            guard let data = try? JSONEncoder().encode(remoteSessionOrderByHost) else {
                return
            }
            preferences.setData(data, Keys.remoteSessionOrderByHost)
        }

        private func loadStringSet(for key: Keys) -> Set<String> {
            guard
                let data = preferences.data(key),
                let decoded = try? JSONDecoder().decode([String].self, from: data)
            else {
                return []
            }
            return Set(decoded)
        }

        private func saveStringSet(_ set: Set<String>, for key: Keys) {
            guard let data = try? JSONEncoder().encode(Array(set).sorted()) else {
                return
            }
            preferences.setData(data, key)
        }

        /// Mirror pairId → display-name into the shared App Group container so the
        /// Notification Service Extension can label notifications by host.
        private func mirrorHostNamesToAppGroup() {
            let duplicateHostNames = Dictionary(grouping: pairedHosts, by: \.hostName)
                .filter { $0.value.count > 1 }
                .keys
            let mapping = Dictionary(uniqueKeysWithValues: pairedHosts.map { host in
                let showUsername = host.customName == nil
                    && duplicateHostNames.contains(host.hostName)
                return (host.id, host.displayName(showUsername: showUsername))
            })
            PairedHostNameStore.save(mapping)
        }

        // MARK: - Pairing Management

        /// Add a new paired host
        public func addPairing(_ host: PairedHost) {
            if let index = pairedHosts.firstIndex(where: { $0.id == host.id }) {
                pairedHosts[index] = host
            } else {
                pairedHosts.append(host)
            }
        }

        /// Remove a paired host by ID
        public func removePairing(id: String) {
            pairedHosts.removeAll { $0.id == id }
            remoteSessionOrderByHost.removeValue(forKey: id)
            expandedHostIDs.remove(id)
            collapsedByHostIDs.remove(id)
            roomVisitHistory.removeHost(.remote(hostID: id))
        }

        /// Get a paired host by ID
        public func getPairing(id: String) -> PairedHost? {
            pairedHosts.first { $0.id == id }
        }

        /// Update a paired host (e.g., custom name)
        public func updatePairing(_ host: PairedHost) {
            if let index = pairedHosts.firstIndex(where: { $0.id == host.id }) {
                pairedHosts[index] = host
            }
        }

        public func moveHostPairings(fromOffsets source: IndexSet, toOffset destination: Int) {
            pairedHosts = RemoteHostOrder.moving(
                pairedHosts,
                fromOffsets: source,
                toOffset: destination
            )
        }

        /// Clear all pairings
        public func clearAllPairings() {
            pairedHosts = []
            remoteSessionOrderByHost = [:]
            expandedHostIDs = []
            collapsedByHostIDs = []
            roomVisitHistory = RoomVisitHistory()
        }

        public func isHostExpanded(_ hostID: String, isMultiHost: Bool) -> Bool {
            switch roomGroupingMode {
            case .activityFirst:
                isMultiHost ? expandedHostIDs.contains(hostID) : !collapsedByHostIDs.contains(hostID)
            case .byHost:
                !collapsedByHostIDs.contains(hostID)
            }
        }

        public func toggleHostExpanded(_ hostID: String, isMultiHost: Bool) {
            let currentlyExpanded = isHostExpanded(hostID, isMultiHost: isMultiHost)
            setHostExpanded(!currentlyExpanded, for: hostID, isMultiHost: isMultiHost)
        }

        public func setHostExpanded(_ expanded: Bool, for hostID: String, isMultiHost: Bool) {
            if roomGroupingMode == .activityFirst, isMultiHost {
                if expanded {
                    expandedHostIDs.insert(hostID)
                } else {
                    expandedHostIDs.remove(hostID)
                }
            } else {
                if expanded {
                    collapsedByHostIDs.remove(hostID)
                } else {
                    collapsedByHostIDs.insert(hostID)
                }
            }
        }

        public func expandAllHosts(isMultiHost: Bool) {
            if roomGroupingMode == .activityFirst, isMultiHost {
                expandedHostIDs = Set(pairedHosts.map(\.id))
            } else {
                collapsedByHostIDs = []
            }
        }

        public func collapseAllHosts(isMultiHost: Bool) {
            if roomGroupingMode == .activityFirst, isMultiHost {
                expandedHostIDs = []
            } else {
                collapsedByHostIDs = Set(pairedHosts.map(\.id))
            }
        }

        public func recordRoomVisit(hostID: String, sessionName: String, at now: Date = Date()) {
            roomVisitHistory.record(host: .remote(hostID: hostID), sessionName: sessionName, at: now)
        }

        public func lastVisitedRoom(hostID: String, sessionName: String) -> Date? {
            roomVisitHistory.lastVisited(host: .remote(hostID: hostID), sessionName: sessionName)
        }

        public func recordAgentVisit(_ agentID: AgentID, at now: Date = Date()) {
            agentVisitHistory.record(agentID, at: now)
        }

        public func lastVisitedAgent(_ agentID: AgentID) -> Date? {
            agentVisitHistory.lastVisited(agentID, relativeTo: Date())
        }

        public func remoteSessionOrder(for hostId: String) -> [String] {
            remoteSessionOrderByHost[hostId] ?? []
        }

        public func setRemoteSessionOrder(_ sessionNames: [String], for hostId: String) {
            let normalized = RemoteRoomOrder.normalized(sessionNames)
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

        // MARK: - Display Helpers

        /// Check if a host's name is duplicated among paired hosts.
        ///
        /// Use this to determine whether to show the username for disambiguation.
        /// - Parameter host: The host to check
        /// - Returns: True if another paired host has the same hostName
        public func hasDuplicateHostName(for host: PairedHost) -> Bool {
            host.hasDuplicateName(in: pairedHosts)
        }
    }
#endif

import CSQLite
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
#if os(macOS)
    import CtrlxVaultCore
    import CtrlxVaultProtocol
#endif

/// Native automation capabilities around Antigravity CLI's native hooks.
/// Installation, supervision, state and telemetry keep their existing owner.
public actor AntigravityPluginCore: AgentPluginMaintenance, AgentWorkflowProviding, AgentPromptProviding, AgentSessionRenaming, PluginDeferredIngress, PluginAutomaticPermissionDelivery, PluginVerifiedResponseDelivery {
    public static let pluginID = "antigravity"
    public static let terminalLaunchArguments = ["--settings", #"{"altScreenMode":"always","showFeedbackSurvey":false}"#]
    static let supportedCLIVersions = "agy 1.5.x or 1.6.x"
    public nonisolated let sidecar: any PluginCore
    let chatHistory = AntigravityContextExporter.ChatHistory()
    /// Maps conversationID -> standardized Gemini config root verified via
    /// hook `artifactDirectoryPath` against allowed roots (D08).
    var knownConversationRoots: [String: String] = [:]
    var nativeStateTask: Task<Void, Never>?
    var nativeStateNeedsPaneRefresh = false
    var host: (any PluginHost)?
    var nativeFormResponses: [String: AntigravityNativeFormResponseState] = [:]
    var nativeFormSequences: [String: UInt64] = [:]
    var nativeForms: [String: AntigravityNativeForm] = [:]
    var formTasks: [String: Task<Void, Never>] = [:]
    private var lastObservedSequence: UInt64 = 0

    func nextObservedSequence() -> UInt64 {
        lastObservedSequence = max(lastObservedSequence + 1, UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000))
        return lastObservedSequence
    }

    #if os(macOS)
        @Dependency(AccountRegistryClient.self) var accountRegistry
        @Dependency(VaultMetadataClient.self) var vaultMetadata
        @Dependency(VaultHelperClient.self) var vaultHelper
        @Dependency(AntigravityAccountProbeClient.self) var accountProbe
    #endif
    /// Memory-only loopback ConversationService endpoints harvested from private
    /// ingress hooks, bound to process instance + sequence. Stripped before
    /// forwarding frames to the sidecar.
    struct RegisteredLSEndpoint: Sendable {
        let peer: PluginIngressPeer?
        let processID: String?
        let runtimeID: String?
        let conversationID: String
        let eventName: String?
        let sequence: UInt64
        let order: UInt64
        let endpoint: AntigravityLSEndpoint?
        let recordedAt: ContinuousClock.Instant

        func matches(processID: String, runtimeID: String) -> Bool {
            if let peer {
                guard let pid = Int32(processID) else { return false }
                return peer.contains(processID: pid, runtimeID: runtimeID)
            }
            guard let storedPID = self.processID, let storedRuntime = self.runtimeID else {
                return false
            }
            return storedPID == processID && storedRuntime == runtimeID
        }

        var parentChainKey: [String]? {
            guard let peer else { return nil }
            let parents = peer.processes.dropFirst().map(\.runtimeID)
            return parents.isEmpty ? peer.processes.map(\.runtimeID) : parents
        }

        func hasSameParentChain(as other: Self) -> Bool {
            if let lhs = parentChainKey, let rhs = other.parentChainKey {
                return lhs == rhs
            }
            if let lhsRuntime = runtimeID, let rhsRuntime = other.runtimeID {
                return lhsRuntime == rhsRuntime
            }
            return false
        }
    }

    var lsEndpointsByPane: [String: [RegisteredLSEndpoint]] = [:]
    private var lsEndpointOrder: UInt64 = 0
    private let pluginVersion: String?
    var settings = AntigravitySettings()
    var settingsLoadError: String?
    var command = "agy"
    var additionalConfigFolders: [String] = []
    var nativeAuthentication = ""
    struct PendingStop {
        let sequence: UInt64
        let conversationID: String?
        let nativeTurnID: String?
        let peer: PluginIngressPeer?
        let recordedAt: ContinuousClock.Instant
        let task: Task<Void, Never>
    }

    var pendingStops: [String: PendingStop] = [:]
    var supersededStops: [String: [PendingStop]] = [:]

    private struct VerifiedCLIVersionStamp: Hashable {
        let resolvedPath: String
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        static func read(_ executable: String, pathEnv: String?) -> Self? {
            guard let resolved = Self.resolvePath(executable, pathEnv: pathEnv) else { return nil }
            var info = stat()
            guard stat(resolved, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            return Self(
                resolvedPath: resolved,
                device: UInt64(info.st_dev),
                inode: UInt64(info.st_ino),
                size: Int64(info.st_size),
                modifiedSeconds: info.st_mtimespec.tv_sec,
                modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                changedSeconds: info.st_ctimespec.tv_sec,
                changedNanoseconds: info.st_ctimespec.tv_nsec
            )
        }

        private static func resolvePath(_ executable: String, pathEnv: String?) -> String? {
            guard !executable.isEmpty else { return nil }
            let fm = FileManager.default
            if executable.contains("/") {
                guard executable.hasPrefix("/"), fm.isExecutableFile(atPath: executable) else { return nil }
                return URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
            }
            let searchPath = pathEnv ?? ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
            for entry in searchPath.split(separator: ":", omittingEmptySubsequences: false) {
                guard entry.hasPrefix("/") else { return nil }
                let candidate = URL(fileURLWithPath: String(entry), isDirectory: true)
                    .appendingPathComponent(executable).path
                if fm.isExecutableFile(atPath: candidate) {
                    return URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
                }
            }
            return nil
        }
    }

    private var verifiedCLIVersionCache: [VerifiedCLIVersionStamp: String] = [:]

    /// Always strips loopback LS credentials and internal core-only flags before
    /// any frame reaches the sidecar.
    private func stripLSEndpointCredentials(from frame: IngressFrame) -> (stripped: IngressFrame, address: String?, csrf: String?) {
        let addr = frame.context["CTRLX_AGY_LS_ADDRESS"]
        let csrf = frame.context["CTRLX_AGY_CSRF_TOKEN"]
        let hadInternalFlag = frame.context["CTRLX_HISTORICAL_WORKFLOW_ONLY"] != nil
        guard addr != nil || csrf != nil || hadInternalFlag else { return (frame, nil, nil) }
        var stripped = frame.context
        stripped.removeValue(forKey: "CTRLX_AGY_LS_ADDRESS")
        stripped.removeValue(forKey: "CTRLX_AGY_CSRF_TOKEN")
        stripped.removeValue(forKey: "CTRLX_HISTORICAL_WORKFLOW_ONLY")
        return (IngressFrame(pluginID: frame.pluginID, context: stripped, payload: frame.payload), addr, csrf)
    }

    private func withHistoricalWorkflowOnlyContext(_ frame: IngressFrame) -> IngressFrame {
        var context = frame.context
        context["CTRLX_HISTORICAL_WORKFLOW_ONLY"] = "1"
        return IngressFrame(pluginID: frame.pluginID, context: context, payload: frame.payload)
    }

    /// Registers or clears the LS endpoint for the sending process instance ONLY
    /// after verifying kernel peer ownership and per-instance sequence ordering.
    /// Entries are isolated per process instance so a successor process whose
    /// `SessionStart` arrives before Host refreshes `eventOrigin` still keeps its
    /// own endpoint without ever borrowing a stale origin or allowing delayed
    /// hooks from an older process to overwrite or hijack it.
    private func updateLSEndpoint(
        pane: String?,
        address: String?,
        csrf: String?,
        payload: [String: Any]?
    ) async {
        guard let pane, !pane.isEmpty else { return }
        let peer = PluginIngressPeer.current
        let origin = await host?.eventOrigin(paneID: pane)
        let matchedOrigin: PluginEventOrigin? = {
            guard let origin else { return nil }
            if let peer {
                guard let pid = Int32(origin.processID), peer.contains(processID: pid, runtimeID: origin.runtimeID) else {
                    return nil
                }
            }
            return origin
        }()
        // Require either a kernel-verified ingress peer or (only when no peer-verified
        // slots exist for this pane) a Host-verified origin.
        var slots = lsEndpointsByPane[pane] ?? []
        if peer == nil {
            guard matchedOrigin != nil, !slots.contains(where: { $0.peer != nil }) else {
                return
            }
        }

        let conversationID = payload?["conversationId"] as? String
        let eventName = payload?["hookEventName"] as? String
        let sequence = payload?["sourceSequence"] as? UInt64 ?? 0
        let validConversation = conversationID.flatMap { UUID(uuidString: $0) != nil ? $0 : nil }
        let candidateEndpoint: AntigravityLSEndpoint? = if let address, let csrf {
            AntigravityLSEndpoint(address: address, csrfToken: csrf)
        } else {
            nil
        }
        lsEndpointOrder &+= 1
        let now = ContinuousClock.now
        let incoming = RegisteredLSEndpoint(
            peer: peer,
            processID: matchedOrigin?.processID,
            runtimeID: matchedOrigin?.runtimeID,
            conversationID: validConversation ?? "",
            eventName: eventName,
            sequence: sequence,
            order: lsEndpointOrder,
            endpoint: validConversation != nil ? candidateEndpoint : nil,
            recordedAt: now
        )

        if let index = slots.firstIndex(where: { incoming.hasSameParentChain(as: $0) }) {
            let existing = slots[index]
            if existing.peer != nil, peer == nil {
                return
            }
            // Reject out-of-order delayed frames from the same process instance.
            if existing.sequence > 0, sequence > 0, sequence < existing.sequence {
                return
            }
            if validConversation != nil, candidateEndpoint != nil {
                slots[index] = incoming
            } else if eventName == "SessionStart" || (validConversation != nil && existing.conversationID != validConversation) {
                // Explicit SessionStart without endpoint or conversation switch clears prior endpoint.
                slots[index] = RegisteredLSEndpoint(
                    peer: peer ?? existing.peer,
                    processID: matchedOrigin?.processID ?? existing.processID,
                    runtimeID: matchedOrigin?.runtimeID ?? existing.runtimeID,
                    conversationID: validConversation ?? existing.conversationID,
                    eventName: eventName,
                    sequence: max(existing.sequence, sequence),
                    order: lsEndpointOrder,
                    endpoint: nil,
                    recordedAt: now
                )
            }
            lsEndpointsByPane[pane] = slots
            return
        }

        guard incoming.endpoint != nil || eventName == "SessionStart" else { return }
        slots.append(incoming)
        if slots.count > 16 {
            slots.removeFirst(slots.count - 16)
        }
        lsEndpointsByPane[pane] = slots
    }

    func resolvedLSEndpoint(paneID: String, processID: String, runtimeID: String, conversationID: String) -> AntigravityLSEndpoint? {
        let matching = (lsEndpointsByPane[paneID] ?? [])
            .filter { $0.matches(processID: processID, runtimeID: runtimeID) }
            .sorted { lhs, rhs in
                if lhs.sequence != rhs.sequence {
                    return lhs.sequence < rhs.sequence
                }
                return lhs.order < rhs.order
            }
        var activeConversation: String?
        var activeEndpoint: AntigravityLSEndpoint?
        for entry in matching {
            if let endpoint = entry.endpoint, !entry.conversationID.isEmpty {
                activeConversation = entry.conversationID
                activeEndpoint = endpoint
            } else if entry.eventName == "SessionStart" || (!entry.conversationID.isEmpty && entry.conversationID != activeConversation) {
                if !entry.conversationID.isEmpty {
                    activeConversation = entry.conversationID
                }
                activeEndpoint = nil
            }
        }
        guard activeConversation == conversationID else { return nil }
        return activeEndpoint
    }

    nonisolated static func verifiedConfigurationRoot(from invocation: AgentResumeInvocation) -> String? {
        guard invocation.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil else {
            return nil
        }
        if let override = invocation.configurationRoots["ANTIGRAVITY_GEMINI_DIR"] {
            guard override.hasPrefix("/"), !override.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return nil
            }
            return URL(fileURLWithPath: override).standardizedFileURL.path
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini")
            .standardizedFileURL
            .path
    }

    nonisolated static func verifiedAppDataRoot(from invocation: AgentResumeInvocation) -> String? {
        if let appData = invocation.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] {
            guard appData.hasPrefix("/"), !appData.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return nil
            }
            return URL(fileURLWithPath: appData).resolvingSymlinksInPath().path
        }
        return verifiedConfigurationRoot(from: invocation).map {
            URL(fileURLWithPath: $0).appendingPathComponent("antigravity-cli").resolvingSymlinksInPath().path
        }
    }

    /// Detects non-top-level Antigravity conversations (subagents / Best-of-N arms)
    /// via native summary metadata or live kernel presence lock contradiction on the
    /// sending process so they never hijack pane bindings, LS endpoints, or pending Stops.
    static func summaryMarksNonTopLevel(databasePath: String, conversationID: String) -> Bool {
        var info = stat()
        guard lstat(databasePath, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        var handle: OpaquePointer?
        var openStatus = sqlite3_open_v2(databasePath, &handle, SQLITE_OPEN_READWRITE, nil)
        if openStatus != SQLITE_OK {
            if let handle {
                sqlite3_close(handle)
            }
            handle = nil
            openStatus = sqlite3_open_v2(databasePath, &handle, SQLITE_OPEN_READONLY, nil)
        }
        guard openStatus == SQLITE_OK, let handle else {
            if let handle {
                sqlite3_close(handle)
            }
            return false
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 50)
        guard sqlite3_exec(handle, "PRAGMA query_only = ON; PRAGMA trusted_schema = OFF;", nil, nil, nil) == SQLITE_OK else {
            return false
        }

        let candidateSet: Set<String> = [
            "parent_conversation_id",
            "spawner_conversation_id",
            "nesting_depth",
            "non_top_level",
            "battle_id",
        ]
        var availableColumns: [String] = []
        do {
            var infoStmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "PRAGMA table_info(conversation_summaries);", -1, &infoStmt, nil) == SQLITE_OK, let infoStmt else {
                return false
            }
            defer { sqlite3_finalize(infoStmt) }
            while sqlite3_step(infoStmt) == SQLITE_ROW {
                if let namePtr = sqlite3_column_text(infoStmt, 1) {
                    let name = String(cString: namePtr)
                    if candidateSet.contains(name) {
                        availableColumns.append(name)
                    }
                }
            }
        }
        guard !availableColumns.isEmpty else { return false }

        let sql = "SELECT \(availableColumns.joined(separator: ", ")) FROM conversation_summaries WHERE LOWER(conversation_id) = LOWER(?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard conversationID.withCString({ sqlite3_bind_text(stmt, 1, $0, -1, transient) }) == SQLITE_OK else {
            return false
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return false }

        for (index, column) in availableColumns.enumerated() {
            let col = Int32(index)
            let type = sqlite3_column_type(stmt, col)
            guard type != SQLITE_NULL else { continue }
            switch column {
            case "parent_conversation_id",
                 "spawner_conversation_id",
                 "battle_id":
                if let ptr = sqlite3_column_text(stmt, col) {
                    let value = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty {
                        return true
                    }
                }
            default:
                if type == SQLITE_INTEGER {
                    if sqlite3_column_int64(stmt, col) > 0 {
                        return true
                    }
                } else if type == SQLITE_FLOAT {
                    if sqlite3_column_double(stmt, col) > 0 {
                        return true
                    }
                } else if let ptr = sqlite3_column_text(stmt, col) {
                    let value = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if value == "true" || value == "yes" || (Int(value) ?? 0) > 0 {
                        return true
                    }
                }
            }
        }
        return false
    }

    private enum IngressConversationDisposition {
        case allow
        case drop
        case historicalWorkflowOnly
    }

    private static func peerParentChainKey(_ peer: PluginIngressPeer?) -> [String]? {
        guard let peer else { return nil }
        let parents = peer.processes.dropFirst().map(\.runtimeID)
        return parents.isEmpty ? peer.processes.map(\.runtimeID) : parents
    }

    private static func hasSameProcessParentChain(_ lhs: PluginIngressPeer?, _ rhs: PluginIngressPeer?) -> Bool {
        guard let lhsKey = peerParentChainKey(lhs), let rhsKey = peerParentChainKey(rhs) else {
            return false
        }
        return lhsKey == rhsKey
    }

    private func sameProcessPriorConversation(pane: String, peer: PluginIngressPeer, incomingConversation: String) -> String? {
        if
            let pending = pendingStops[pane],
            Self.hasSameProcessParentChain(peer, pending.peer),
            let conv = pending.conversationID, !conv.isEmpty,
            conv.caseInsensitiveCompare(incomingConversation) != .orderedSame {
            return conv
        }
        if let superseded = supersededStops[pane] {
            for entry in superseded where Self.hasSameProcessParentChain(peer, entry.peer) {
                if let conv = entry.conversationID, !conv.isEmpty,
                   conv.caseInsensitiveCompare(incomingConversation) != .orderedSame {
                    return conv
                }
            }
        }
        if let slots = lsEndpointsByPane[pane] {
            for slot in slots where Self.hasSameProcessParentChain(peer, slot.peer) {
                if !slot.conversationID.isEmpty,
                   slot.conversationID.caseInsensitiveCompare(incomingConversation) != .orderedSame {
                    return slot.conversationID
                }
            }
        }
        return nil
    }

    private func resolveLivePresence(
        peer: PluginIngressPeer?,
        matchedOrigin: PluginEventOrigin?,
        configurationRoot: String
    ) async -> AntigravityPresenceOwnershipState {
        @Dependency(AntigravityLSEndpointDiscoveryClient.self) var discovery
        if let matchedOrigin {
            return await discovery.livePresence(
                matchedOrigin.processID,
                matchedOrigin.runtimeID,
                configurationRoot
            )
        }
        guard let peer else { return .unknown }
        let candidates: [PluginIngressPeer.Process] = if peer.processes.count > 1 {
            Array(peer.processes.dropFirst().prefix(3))
        } else {
            peer.processes
        }
        var sawUnknown = false
        for candidate in candidates {
            let state = await discovery.livePresence(
                String(candidate.processID),
                candidate.runtimeID,
                configurationRoot
            )
            switch state {
            case .verified:
                return state
            case .unknown:
                sawUnknown = true
            case .none:
                break
            }
        }
        return sawUnknown ? .unknown : .none
    }

    private static func workflowOnlyEvent(from event: PluginEvent) -> PluginEvent? {
        guard event.workflow != nil || event.emptyStopTurn != nil else { return nil }
        var workflowOnly = PluginEvent(
            pluginID: event.pluginID,
            sessionID: event.sessionID,
            state: nil,
            notification: nil,
            appActions: [],
            tmuxPane: event.tmuxPane,
            projectPath: event.projectPath,
            permissionMode: nil,
            workflow: event.workflow,
            workflowBridgeVersion: event.workflowBridgeVersion,
            conversationStarted: nil,
            sourceSequence: event.sourceSequence
        )
        workflowOnly.nativeStateRevision = event.nativeStateRevision
        workflowOnly.emptyStopTurn = event.emptyStopTurn
        return workflowOnly
    }

    private func classifyIngressConversation(pane: String?, event: String?, payload: [String: Any]) async -> IngressConversationDisposition {
        if (payload["isSubagent"] as? Bool) == true {
            return .drop
        }
        for key in ["parentConversationId", "spawnerConversationId"] {
            if let value = payload[key] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .drop
            }
        }
        guard
            let rawConversation = payload["conversationId"] as? String,
            let conversationUUID = UUID(uuidString: rawConversation) else {
            return .allow
        }
        let incomingConversation = conversationUUID.uuidString.lowercased()
        let peer = PluginIngressPeer.current

        let matchedOrigin: PluginEventOrigin?
        if
            let pane, !pane.isEmpty,
            let peer,
            let origin = await host?.eventOrigin(paneID: pane),
            let originPID = Int32(origin.processID),
            peer.contains(processID: originPID, runtimeID: origin.runtimeID) {
            matchedOrigin = origin
        } else {
            matchedOrigin = nil
        }
        let matchesActiveOrigin = matchedOrigin?.conversationID.caseInsensitiveCompare(incomingConversation) == .orderedSame
        if event != "SessionStart", matchesActiveOrigin {
            return .allow
        }

        let priorConversation: String? = if let pane, !pane.isEmpty, let peer, matchedOrigin == nil {
            sameProcessPriorConversation(pane: pane, peer: peer, incomingConversation: incomingConversation)
        } else {
            nil
        }
        let hasSameProcessDifferentConversation = (matchedOrigin != nil && !matchesActiveOrigin) || priorConversation != nil

        let invocation: AgentResumeInvocation? = if let matchedOrigin {
            await host?.processInvocation(matching: matchedOrigin)
        } else {
            nil
        }

        var trustedAppDataRoots = Set(
            allConfigRoots().map {
                URL(fileURLWithPath: $0).appendingPathComponent("antigravity-cli").resolvingSymlinksInPath().path
            }
        )
        if let verifiedAppData = invocation.flatMap(Self.verifiedAppDataRoot(from:)) {
            trustedAppDataRoots.insert(verifiedAppData)
        }

        var summaryDatabases: [String] = []
        if let artifactPath = payload["artifactDirectoryPath"] as? String, artifactPath.hasPrefix("/") {
            let artifact = URL(fileURLWithPath: artifactPath).resolvingSymlinksInPath()
            let brainDir = artifact.deletingLastPathComponent()
            let appDataDir = brainDir.deletingLastPathComponent()
            if
                artifact.lastPathComponent.caseInsensitiveCompare(incomingConversation) == .orderedSame,
                brainDir.lastPathComponent == "brain",
                trustedAppDataRoots.contains(appDataDir.path) {
                summaryDatabases.append(appDataDir.appendingPathComponent("conversation_summaries.db").path)
            }
        }
        if let verifiedAppData = invocation.flatMap(Self.verifiedAppDataRoot(from:)) {
            let dbPath = URL(fileURLWithPath: verifiedAppData).appendingPathComponent("conversation_summaries.db").path
            if !summaryDatabases.contains(dbPath) {
                summaryDatabases.append(dbPath)
            }
        }
        if summaryDatabases.contains(where: { Self.summaryMarksNonTopLevel(databasePath: $0, conversationID: incomingConversation) }) {
            return .drop
        }

        let configurationRoot: String?
        if let invocation {
            configurationRoot = Self.verifiedConfigurationRoot(from: invocation)
        } else if let artifactPath = payload["artifactDirectoryPath"] as? String, artifactPath.hasPrefix("/") {
            let resolvedArtifact = URL(fileURLWithPath: artifactPath).resolvingSymlinksInPath()
            configurationRoot = allConfigRoots().first { root in
                let expected = URL(fileURLWithPath: root)
                    .appendingPathComponent("antigravity-cli/brain/" + incomingConversation)
                    .resolvingSymlinksInPath()
                return resolvedArtifact == expected
            }
        } else {
            configurationRoot = nil
        }

        if event == "SessionStart" {
            // R2: A UUID SessionStart without a kernel-captured ingress peer has no
            // process-ownership proof and will always be rejected by the Host; drop it
            // before it can clear active forms or mutate knownConversationRoots/pendingStops.
            guard let peer else {
                return .drop
            }
            let hasArtifactPath = (payload["artifactDirectoryPath"] as? String)?.isEmpty == false
            // R1 & R2: A SessionStart that would switch away from a live same-process
            // conversation—or any SessionStart carrying an artifact path while
            // Host origin is absent—must prove top-level ownership via live presence.
            guard hasSameProcessDifferentConversation || configurationRoot != nil || hasArtifactPath else {
                return .allow
            }
            guard let configurationRoot else {
                return .drop
            }
            let presence = await resolveLivePresence(
                peer: peer,
                matchedOrigin: matchedOrigin,
                configurationRoot: configurationRoot
            )
            if case let .verified(liveRoot) = presence,
               liveRoot.caseInsensitiveCompare(incomingConversation) == .orderedSame {
                return .allow
            }
            return .drop
        }

        guard hasSameProcessDifferentConversation else {
            return .allow
        }

        let nativeTurnID = (payload["nativeTurnID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if event == "Stop", !nativeTurnID.isEmpty {
            // R4: After the process moved to another top-level conversation, a
            // non-subagent historical Stop must still settle and reach workflow
            // routing without overwriting the active conversation's plugin state.
            if let configurationRoot {
                let presence = await resolveLivePresence(
                    peer: peer,
                    matchedOrigin: matchedOrigin,
                    configurationRoot: configurationRoot
                )
                if case let .verified(liveRoot) = presence,
                   liveRoot.caseInsensitiveCompare(incomingConversation) == .orderedSame {
                    return .allow
                }
            }
            return .historicalWorkflowOnly
        }

        guard let configurationRoot else {
            return .allow
        }
        let presence = await resolveLivePresence(
            peer: peer,
            matchedOrigin: matchedOrigin,
            configurationRoot: configurationRoot
        )
        if case let .verified(liveRoot) = presence,
           liveRoot.caseInsensitiveCompare(incomingConversation) != .orderedSame {
            return .drop
        }
        return .allow
    }

    public func deferIngress(_ frame: IngressFrame, emit: @escaping @Sendable (PluginEvent) async -> Void) async -> Bool {
        let strippedResult = stripLSEndpointCredentials(from: frame)
        let strippedFrame = strippedResult.stripped
        guard
            let payload = try? JSONSerialization.jsonObject(with: strippedFrame.payload) as? [String: Any],
            let event = payload["hookEventName"] as? String,
            let pane = strippedFrame.tmuxPane, let sequence = payload["sourceSequence"] as? UInt64, sequence > 0 else { return false }
        let disposition = await classifyIngressConversation(pane: pane, event: event, payload: payload)
        switch disposition {
        case .drop:
            return true
        case .historicalWorkflowOnly:
            let isSuccess = ["NO_TOOL_CALL", "TERMINAL_STEP_TYPE", "INJECTED_RESPONSE"].contains(payload["terminationReason"] as? String ?? "")
            let needsFinalDecision = event == "Stop" && (payload["fullyIdle"] as? Bool == true || !isSuccess)
            guard needsFinalDecision else { return false }
            let incomingConversation = (payload["conversationId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let incomingTurn = (payload["nativeTurnID"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let historicalFrame = withHistoricalWorkflowOnlyContext(strippedFrame)
            let sidecar = sidecar
            let clock = ContinuousClock()
            let task = Task { [weak self] in
                let deadline = clock.now.advanced(by: .seconds(60))
                while !Task.isCancelled, clock.now < deadline {
                    if let settled = await sidecar.handleIngress(historicalFrame) {
                        guard !Task.isCancelled else { return }
                        await self?.emitHistoricalSettled(
                            settled,
                            pane: pane,
                            sequence: sequence,
                            conversationID: incomingConversation,
                            emit: emit
                        )
                        return
                    }
                    try? await clock.sleep(for: .milliseconds(100))
                }
                await self?.expireHistoricalStop(pane: pane, sequence: sequence, conversationID: incomingConversation)
            }
            retainSupersededStop(
                .init(
                    sequence: sequence,
                    conversationID: incomingConversation,
                    nativeTurnID: incomingTurn,
                    peer: PluginIngressPeer.current,
                    recordedAt: .now,
                    task: task
                ),
                pane: pane
            )
            return true
        case .allow:
            break
        }
        await updateLSEndpoint(pane: pane, address: strippedResult.address, csrf: strippedResult.csrf, payload: payload)
        let frame = strippedFrame
        if
            let id = payload["conversationId"] as? String, UUID(uuidString: id) != nil,
            let path = payload["artifactDirectoryPath"] as? String, path.hasPrefix("/") {
            let resolvedArtifact = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let matchedRoot = allConfigRoots().first { root in
                let expected = URL(fileURLWithPath: root)
                    .appendingPathComponent("antigravity-cli/brain/" + id)
                    .resolvingSymlinksInPath()
                return resolvedArtifact == expected
            }
            if let matchedRoot {
                if knownConversationRoots[id] != matchedRoot {
                    knownConversationRoots[id] = matchedRoot
                    nativeStateNeedsPaneRefresh = true
                }
            } else {
                knownConversationRoots.removeValue(forKey: id)
            }
        }
        if await deferNativeForm(frame, payload: payload, event: event, pane: pane, emit: emit) {
            return true
        }
        let isSuccess = ["NO_TOOL_CALL", "TERMINAL_STEP_TYPE", "INJECTED_RESPONSE"].contains(payload["terminationReason"] as? String ?? "")
        let needsFinalDecision = event == "Stop" && (payload["fullyIdle"] as? Bool == true || !isSuccess)
        let incomingConversation = (payload["conversationId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let incomingTurn = (payload["nativeTurnID"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if let pending = pendingStops[pane], sequence <= pending.sequence {
            // Late failures still pass the sidecar's final-state check before
            // the workflow router checks their ownership.
            return event == "Stop" && isSuccess
        }
        if event == "PostInvocation", let existing = pendingStops[pane] {
            let isDistinctNextTurn = existing.conversationID != nil
                && existing.conversationID == incomingConversation
                && existing.nativeTurnID != nil
                && incomingTurn != nil
                && existing.nativeTurnID != incomingTurn
            let isDistinctConversationSwitch = existing.conversationID != nil
                && incomingConversation != nil
                && existing.conversationID != incomingConversation
                && existing.nativeTurnID != nil
            if isDistinctNextTurn || isDistinctConversationSwitch {
                pendingStops.removeValue(forKey: pane)
                retainSupersededStop(existing, pane: pane)
            }
        }
        if event == "PreInvocation" || event == "SessionStart" || event == "Stop" {
            if let existing = pendingStops.removeValue(forKey: pane) {
                let isDistinctNextTurn = (event == "PreInvocation" || event == "Stop")
                    && existing.conversationID != nil
                    && existing.conversationID == incomingConversation
                    && existing.nativeTurnID != nil
                    && incomingTurn != nil
                    && existing.nativeTurnID != incomingTurn
                // R4: Retain an unsettled prior conversation's Stop whether the
                // verified switch arrived via SessionStart, PreInvocation (/new
                // without SessionStart), or Stop.
                let isDistinctConversationSwitch = existing.conversationID != nil
                    && incomingConversation != nil
                    && existing.conversationID != incomingConversation
                    && existing.nativeTurnID != nil
                if isDistinctNextTurn || isDistinctConversationSwitch {
                    retainSupersededStop(existing, pane: pane)
                } else {
                    existing.task.cancel()
                }
            }
            if event == "SessionStart" {
                cancelSupersededStops(pane: pane, retainingDistinctFrom: incomingConversation)
            } else if let incomingConversation, let incomingTurn {
                cancelSupersededStops(pane: pane, conversationID: incomingConversation, nativeTurnID: incomingTurn)
            }
        }
        guard needsFinalDecision else { return false }
        let sidecar = sidecar
        let clock = ContinuousClock()
        let task = Task { [weak self] in
            let deadline = clock.now.advanced(by: .seconds(60))
            while !Task.isCancelled, clock.now < deadline {
                if let settled = await sidecar.handleIngress(frame) {
                    guard !Task.isCancelled else { return }
                    await self?.emitSettled(settled, pane: pane, sequence: sequence, emit: emit)
                    return
                }
                try? await clock.sleep(for: .milliseconds(100))
            }
            await self?.expireStop(pane: pane, sequence: sequence)
        }
        pendingStops[pane] = .init(
            sequence: sequence,
            conversationID: incomingConversation,
            nativeTurnID: incomingTurn,
            peer: PluginIngressPeer.current,
            recordedAt: .now,
            task: task
        )
        return true
    }

    private func retainSupersededStop(_ pending: PendingStop, pane: String) {
        var list = supersededStops[pane] ?? []
        list.append(pending)
        while list.count > 4 {
            list.removeFirst().task.cancel()
        }
        supersededStops[pane] = list
    }

    private func cancelSupersededStops(
        pane: String,
        conversationID: String? = nil,
        nativeTurnID: String? = nil,
        retainingDistinctFrom incomingConversation: String? = nil
    ) {
        guard let list = supersededStops[pane] else { return }
        var remaining: [PendingStop] = []
        for entry in list {
            if let incomingConversation,
               let entryConversation = entry.conversationID,
               entry.nativeTurnID != nil,
               entryConversation != incomingConversation {
                remaining.append(entry)
                continue
            }
            let matches = conversationID == nil
                || (entry.conversationID == conversationID && entry.nativeTurnID == nativeTurnID)
            if matches {
                entry.task.cancel()
            } else {
                remaining.append(entry)
            }
        }
        supersededStops[pane] = remaining.isEmpty ? nil : remaining
    }

    private func emitSettled(_ event: PluginEvent, pane: String, sequence: UInt64, emit: @Sendable (PluginEvent) async -> Void) async {
        if pendingStops[pane]?.sequence == sequence {
            pendingStops.removeValue(forKey: pane)
            await emit(event)
            return
        }
        guard let index = supersededStops[pane]?.firstIndex(where: { $0.sequence == sequence }) else { return }
        supersededStops[pane]?.remove(at: index)
        if supersededStops[pane]?.isEmpty == true {
            supersededStops.removeValue(forKey: pane)
        }
        // A newer explicit turn already owns live pane state and questions.
        // Deliver only the prior turn's workflow completion evidence.
        guard let workflowOnly = Self.workflowOnlyEvent(from: event) else { return }
        await emit(workflowOnly)
    }

    private func emitHistoricalSettled(
        _ event: PluginEvent,
        pane: String,
        sequence: UInt64,
        conversationID: String?,
        emit: @Sendable (PluginEvent) async -> Void
    ) async {
        guard let index = supersededStops[pane]?.firstIndex(where: {
            $0.sequence == sequence && $0.conversationID == conversationID
        }) else { return }
        supersededStops[pane]?.remove(at: index)
        if supersededStops[pane]?.isEmpty == true {
            supersededStops.removeValue(forKey: pane)
        }
        guard let workflowOnly = Self.workflowOnlyEvent(from: event) else { return }
        await emit(workflowOnly)
    }

    private func expireStop(pane: String, sequence: UInt64) {
        if pendingStops[pane]?.sequence == sequence {
            pendingStops.removeValue(forKey: pane)
        }
        if let index = supersededStops[pane]?.firstIndex(where: { $0.sequence == sequence }) {
            supersededStops[pane]?.remove(at: index)
            if supersededStops[pane]?.isEmpty == true {
                supersededStops.removeValue(forKey: pane)
            }
        }
    }

    private func expireHistoricalStop(pane: String, sequence: UInt64, conversationID: String?) {
        guard let index = supersededStops[pane]?.firstIndex(where: {
            $0.sequence == sequence && $0.conversationID == conversationID
        }) else { return }
        supersededStops[pane]?.remove(at: index)
        if supersededStops[pane]?.isEmpty == true {
            supersededStops.removeValue(forKey: pane)
        }
    }

    public init(sidecar: any PluginCore, pluginVersion: String? = nil) {
        self.sidecar = sidecar
        self.pluginVersion = pluginVersion
    }

    public func initialize(_ env: PluginEnv, host: any PluginHost) async throws {
        self.host = host
        // R14: Validate & decode strictly on startup (empty / legacy minimal
        // payloads remain valid; malformed providers[] fails closed instead of
        // silently resetting active settings on restart).
        switch validateAndDecodeSettingsPayload(env.settings) {
        case let .success(decoded):
            settingsLoadError = nil
            applyDecodedSettings(decoded)
        case let .failure(validationError):
            settingsLoadError = validationError.message
            throw AgentProviderError(validationError.message)
        }
        try await sidecar.initialize(env, host: host)
        startNativeStateObservation()
    }

    public func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
        let strippedResult = stripLSEndpointCredentials(from: frame)
        let payload = try? JSONSerialization.jsonObject(with: strippedResult.stripped.payload) as? [String: Any]
        if let payload {
            let disposition = await classifyIngressConversation(
                pane: strippedResult.stripped.tmuxPane,
                event: payload["hookEventName"] as? String,
                payload: payload
            )
            switch disposition {
            case .drop:
                return nil
            case .historicalWorkflowOnly:
                guard let settled = await sidecar.handleIngress(withHistoricalWorkflowOnlyContext(strippedResult.stripped)) else {
                    return nil
                }
                return Self.workflowOnlyEvent(from: settled)
            case .allow:
                break
            }
        }
        if !PluginIngressPeer.isReadOnlyPrecheck {
            await updateLSEndpoint(pane: strippedResult.stripped.tmuxPane, address: strippedResult.address, csrf: strippedResult.csrf, payload: payload)
        }
        return await sidecar.handleIngress(strippedResult.stripped)
    }

    public func deliverResponse(sessionID: String, requestID: String, _ response: AgentResponse) async {
        if await deliverNativeForm(sessionID: sessionID, requestID: requestID, response) {
            return
        }
        await sidecar.deliverResponse(sessionID: sessionID, requestID: requestID, response)
    }

    public func deliverVerifiedResponse(sessionID: String, requestID: String, _ response: AgentResponse) async throws {
        try await deliverVerifiedNativeForm(sessionID: sessionID, requestID: requestID, response)
    }

    public func refreshProjects() async {
        await sidecar.refreshProjects()
    }

    public func managedAccountRootsChanged() async {
        nativeStateNeedsPaneRefresh = true
        await sidecar.refreshProjects()
    }

    /// Returns static model options for a configured custom API Provider so
    /// Settings → Model Shortcuts and Fork Panel never trigger `CtrlXVault` /
    /// Touch ID during read-only preparation.
    public func customProviderModelOptions(providerID: String) -> [AgentModelOption]? {
        guard settingsLoadError == nil else { return nil }
        guard let profile = settings.providers.first(where: { $0.id == providerID }) else { return nil }
        let ids = profile.modelIDs
        guard !ids.isEmpty else { return nil }
        return ids.map { modelID in
            AgentModelOption(
                id: modelID,
                name: modelID,
                efforts: Self.effortOrder,
                defaultEffort: profile.reasoningEffort
            )
        }
    }

    func defaultConfigRootPath() -> String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini")
            .standardizedFileURL.path
    }

    func managedConfigRootPaths() -> [String] {
        #if os(macOS)
            return accountRegistry.allManagedRoots(Self.pluginID).map { $0.standardizedFileURL.path }
        #else
            return []
        #endif
    }

    func isManagedConfigRoot(_ root: String) -> Bool {
        let standardized = URL(fileURLWithPath: root).standardizedFileURL.path
        return managedConfigRootPaths().contains(standardized)
    }

    func allConfigRoots() -> [String] {
        var seen = Set<String>()
        let combined = [defaultConfigRootPath()] + managedConfigRootPaths() + additionalConfigFolders
        return combined.compactMap { raw in
            guard raw.hasPrefix("/") else { return nil }
            let std = URL(fileURLWithPath: raw).standardizedFileURL.path
            return seen.insert(std).inserted ? std : nil
        }
    }

    public func commandForLaunch(projectPath: String) async -> LaunchCommand? {
        do { return try await commandForLaunch(projectPath: projectPath, providerID: nil) }
        catch {
            await host?.log(.init(level: .error, message: error.localizedDescription))
            return nil
        }
    }

    public nonisolated var serializesConfigRoots: Bool {
        true
    }

    public func install(configRoot: String?) async throws -> InstallResult {
        let (_, changed) = try await synchronizePlugin(configRoot: configRoot, reinstall: false)
        return changed ? .installed(message: "Antigravity CtrlX plugin installed.") : .alreadyInstalled
    }

    public func uninstall(configRoot: String?) async throws {
        let verifiedExecutable = try await verifyManagedRootIsolationIfNeeded(configRoot)
        try await sidecarUninstall(configRoot: configRoot, commandPath: verifiedExecutable)
    }

    public func installStatus(configRoot: String?) async -> PluginInstallStatus {
        let verifiedExecutable: String?
        do {
            verifiedExecutable = try await verifyManagedRootIsolationIfNeeded(configRoot)
        } catch {
            return .checkFailed(message: error.localizedDescription)
        }
        return await sidecarInstallStatus(configRoot: configRoot, commandPath: verifiedExecutable)
    }

    public func bundledPluginVersion() async throws -> String {
        guard let pluginVersion, AgentPluginResourceClient.isVersion(pluginVersion) else {
            throw AgentPluginInstallError("The bundled Antigravity CtrlX plugin version is unavailable. Restart the updated CtrlX app and retry.")
        }
        return pluginVersion
    }

    public func reinstall(configRoot: String?) async throws -> PluginInstallStatus {
        try await synchronizePlugin(configRoot: configRoot, reinstall: true).0
    }

    private func sidecarInstallStatus(configRoot: String?, commandPath: String?) async -> PluginInstallStatus {
        if let commandPath, let pinned = sidecar as? any PluginMaintenanceExecutableOverriding {
            return await pinned.installStatus(configRoot: configRoot, commandPath: commandPath)
        }
        return await sidecar.installStatus(configRoot: configRoot)
    }

    private func sidecarInstall(configRoot: String?, commandPath: String?) async throws -> InstallResult {
        if let commandPath, let pinned = sidecar as? any PluginMaintenanceExecutableOverriding {
            return try await pinned.install(configRoot: configRoot, commandPath: commandPath)
        }
        return try await sidecar.install(configRoot: configRoot)
    }

    private func sidecarUninstall(configRoot: String?, commandPath: String?) async throws {
        if let commandPath, let pinned = sidecar as? any PluginMaintenanceExecutableOverriding {
            try await pinned.uninstall(configRoot: configRoot, commandPath: commandPath)
            return
        }
        try await sidecar.uninstall(configRoot: configRoot)
    }

    private func verifyManagedRootIsolationIfNeeded(_ configRoot: String?) async throws -> String? {
        #if os(macOS)
            guard let configRoot, isManagedConfigRoot(configRoot) else { return nil }
            @Dependency(AgentResumeExecutableClient.self) var executables
            @Dependency(LoginShellPath.self) var loginShellPath
            // R02: Resolve the exact executable via login shell, verify its
            // isolation off-actor, and return that exact absolute path so every
            // maintenance RPC pins it per-request without racing global settings.
            let executable = try await executables.resolve(nil, command)
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = ProcessRunner.effectivePath(
                resolved: loginShellPath.resolve(),
                inherited: env["PATH"]
            )
            env[ManagedAccountPlugin.antigravity.homeEnvironmentVariable] = configRoot
            let verify = accountProbe.verifyManagedIsolation
            try await Task.detached(priority: .userInitiated) {
                try verify(executable, env)
            }.value
            return executable
        #else
            return nil
        #endif
    }

    private func synchronizePlugin(configRoot: String?, reinstall: Bool) async throws -> (PluginInstallStatus, Bool) {
        try Task.checkCancellation()
        let verifiedExecutable = try await verifyManagedRootIsolationIfNeeded(configRoot)
        let target = try await bundledPluginVersion()
        let before = await sidecarInstallStatus(configRoot: configRoot, commandPath: verifiedExecutable)
        try Task.checkCancellation()
        if case let .installed(version) = before, version == nil || !AgentPluginResourceClient.isVersion(version ?? "") {
            throw AgentPluginInstallError("Cannot verify the installed Antigravity plugin version. Check the native plugin before retrying.")
        }
        if
            case let .installed(version) = before, let version,
            AgentPluginResourceClient.isVersion(version),
            !reinstall || version != target, !AgentPluginResourceClient.updateAvailable(installed: version, bundled: target) {
            return (before, false)
        }
        // The sidecar validates ownership and replaces its native cached plugin.
        // Do not uninstall first: a failed install should retain the old plugin.
        _ = try await sidecarInstall(configRoot: configRoot, commandPath: verifiedExecutable)
        try Task.checkCancellation()
        let after = await sidecarInstallStatus(configRoot: configRoot, commandPath: verifiedExecutable)
        try Task.checkCancellation()
        guard
            case let .installed(version) = after, let version,
            AgentPluginResourceClient.isVersion(version),
            !AgentPluginResourceClient.updateAvailable(installed: version, bundled: target) else {
            throw AgentPluginInstallError("Antigravity did not confirm CtrlX plugin version \(target). Retry installation in this configuration folder.")
        }
        return (after, true)
    }

    public func pruneClosedPanes(
        _ targets: [ClosedPanePruneTarget],
        isProcessAlive: @escaping @Sendable (_ processID: Int32, _ runtimeID: String) -> Bool
    ) async {
        guard !targets.isEmpty else { return }
        for target in targets {
            if let slots = lsEndpointsByPane[target.paneID] {
                let remaining = slots.filter { slot in
                    !target.shouldEvict(
                        entryPluginID: Self.pluginID,
                        peer: slot.peer,
                        entryProcessID: slot.processID,
                        entryRuntimeID: slot.runtimeID,
                        recordedAt: slot.recordedAt,
                        isProcessAlive: isProcessAlive
                    )
                }
                lsEndpointsByPane[target.paneID] = remaining.isEmpty ? nil : remaining
            }
            if
                let pending = pendingStops[target.paneID],
                target.shouldEvict(
                    entryPluginID: Self.pluginID,
                    peer: pending.peer,
                    recordedAt: pending.recordedAt,
                    isProcessAlive: isProcessAlive
                ) {
                pending.task.cancel()
                pendingStops.removeValue(forKey: target.paneID)
            }
            if let superseded = supersededStops[target.paneID] {
                var remaining: [PendingStop] = []
                for entry in superseded {
                    if target.shouldEvict(
                        entryPluginID: Self.pluginID,
                        peer: entry.peer,
                        recordedAt: entry.recordedAt,
                        isProcessAlive: isProcessAlive
                    ) {
                        entry.task.cancel()
                    } else {
                        remaining.append(entry)
                    }
                }
                supersededStops[target.paneID] = remaining.isEmpty ? nil : remaining
            }
        }
    }

    public func shutdown() async {
        nativeStateTask?.cancel()
        nativeStateTask = nil
        knownConversationRoots.removeAll()
        for task in formTasks.values {
            task.cancel()
        }
        formTasks.removeAll()
        nativeFormResponses.removeAll()
        nativeForms.removeAll()
        nativeFormSequences.removeAll()
        lsEndpointsByPane.removeAll()
        for pending in pendingStops.values {
            pending.task.cancel()
        }
        pendingStops.removeAll()
        for list in supersededStops.values {
            for entry in list {
                entry.task.cancel()
            }
        }
        supersededStops.removeAll()
        await chatHistory.clear()
        await sidecar.shutdown()
    }

    public func applySettings(_ raw: Data) async -> SettingsResult {
        let decoded: AntigravitySettings
        switch validateAndDecodeSettingsPayload(raw) {
        case let .success(valid):
            decoded = valid
        case let .failure(validationError):
            return .error(field: validationError.field, message: validationError.message)
        }
        let result = await sidecar.applySettings(decoded.sidecarSettingsData())
        if case .applied = result {
            settingsLoadError = nil
            applyDecodedSettings(decoded)
        }
        return result
    }

    /// Applies an external on-disk `settings.json` reload. Unlike GUI saves
    /// (which roll back disk on rejection), a corrupt or unreadable file on
    /// disk marks the plugin fail-closed for new launches until valid settings
    /// are loaded again.
    public func reloadSettingsFromDisk(_ raw: Data) async -> SettingsResult {
        let result = await applySettings(raw)
        if case let .error(_, message) = result {
            settingsLoadError = message
        }
        return result
    }

    private struct SettingsValidationFailure: Error {
        let field: String
        let message: String
    }

    private func validateAndDecodeSettingsPayload(_ data: Data) -> Result<AntigravitySettings, SettingsValidationFailure> {
        guard !data.isEmpty else { return .success(AntigravitySettings()) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(.init(field: "settings", message: "Antigravity settings must be a valid JSON object."))
        }
        if let rawProviders = object["providers"] {
            guard rawProviders is [[String: Any]] else {
                return .failure(.init(field: "providers", message: "Providers must be an array."))
            }
        }
        // R14: Strictly decode so malformed provider entries (e.g., missing
        // name or base_url) are rejected rather than silently resetting settings.
        let decoded: AntigravitySettings
        do {
            decoded = try JSONDecoder().decode(AntigravitySettings.self, from: data)
        } catch {
            let field = object["providers"] != nil ? "providers" : "settings"
            return .failure(.init(
                field: field,
                message: "Invalid Antigravity settings payload: \(error.localizedDescription)"
            ))
        }
        var seenIDs = Set<String>()
        var seenNames = Set<String>()
        for profile in decoded.providers {
            guard AntigravitySettings.isValidProviderID(profile.id) else {
                return .failure(.init(field: "providers", message: "Invalid Antigravity provider ID '\(profile.id)'."))
            }
            guard seenIDs.insert(profile.id).inserted else {
                return .failure(.init(field: "providers", message: "Duplicate Antigravity provider ID '\(profile.id)'."))
            }
            let trimmedName = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else {
                return .failure(.init(field: "providers", message: "Antigravity provider name cannot be empty."))
            }
            guard seenNames.insert(trimmedName.lowercased()).inserted else {
                return .failure(.init(field: "providers", message: "Duplicate Antigravity provider name '\(trimmedName)'."))
            }
            let trimmedURL = profile.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            #if os(macOS)
                // R06: Loopback eligibility is determined strictly by the actual
                // URL; reject stale `direct_loopback` paired with a remote URL
                // and require strict HTTPS for all non-loopback gateways.
                let isLoopbackURL = VaultLaunchSpec.isLoopbackBaseURL(trimmedURL)
                if profile.storageMode == VaultProviderStorageMode.directLoopback.rawValue && !isLoopbackURL {
                    return .failure(.init(
                        field: "providers",
                        message: "Antigravity provider '\(trimmedName)' cannot use direct_loopback storage mode with a non-loopback Base URL."
                    ))
                }
                if !isLoopbackURL {
                    do {
                        _ = try VaultLaunchSpec.normalizedBaseURLString(trimmedURL)
                    } catch {
                        return .failure(.init(
                            field: "providers",
                            message: "Antigravity provider '\(trimmedName)' requires a valid https:// Base URL for remote gateways (plain http:// is allowed only for localhost/127.0.0.1)."
                        ))
                    }
                } else {
                    guard
                        let url = URL(string: trimmedURL),
                        let scheme = url.scheme?.lowercased(),
                        scheme == "http" || scheme == "https",
                        url.host != nil else {
                        return .failure(.init(field: "providers", message: "Antigravity provider '\(trimmedName)' requires a valid Base URL."))
                    }
                }
            #else
                guard
                    let url = URL(string: trimmedURL),
                    let scheme = url.scheme?.lowercased(),
                    scheme == "http" || scheme == "https",
                    url.host != nil else {
                    return .failure(.init(field: "providers", message: "Antigravity provider '\(trimmedName)' requires a valid http:// or https:// Base URL."))
                }
            #endif
            if !profile.model.isEmpty || !(profile.models ?? []).isEmpty {
                let ids = profile.modelIDs
                guard ids.count <= 100, ids.allSatisfy(AgentProviderModels.isValidID), !ids.contains(where: { $0.hasPrefix("-") }) else {
                    return .failure(.init(field: "providers", message: "Antigravity provider '\(trimmedName)' contains invalid model IDs."))
                }
            }
            guard AntigravitySettings.isValidEnvironmentKey(profile.environmentKey) else {
                return .failure(.init(field: "providers", message: "Invalid environment key '\(profile.environmentKey)' for provider '\(trimmedName)'."))
            }
            if let effort = profile.reasoningEffort, !effort.isEmpty, !AntigravitySettings.isValidEffort(effort) {
                return .failure(.init(field: "providers", message: "Unsupported reasoning effort '\(effort)' for provider '\(trimmedName)'."))
            }
        }
        return .success(decoded)
    }

    private func applyDecodedSettings(_ decoded: AntigravitySettings) {
        settings = decoded
        additionalConfigFolders = decoded.additionalConfigFolders.filter { $0.hasPrefix("/") }
        nativeAuthentication = decoded.nativeAuthentication
        command = decoded.commandPath
    }

    private func readSettings(_ data: Data) {
        applyDecodedSettings(AntigravitySettings.decode(from: data))
    }

    public nonisolated var workflowCapabilities: AgentWorkflowCapabilities {
        .init(maximumInputBytes: 256 * 1_024, mediaTypes: ["image/png", "image/jpeg"])
    }

    public nonisolated var workflowComposer: AgentWorkflowComposer {
        .init(
            prompt: "> ",
            enclosedByRules: true,
            pendingInputHints: ["media attached"],
            coloredPlaceholders: [
                "Auto mode: edits & safe commands auto-approved (shift+tab to cycle)",
                "Plan mode: research & plan only (shift+tab to cycle)",
                "Accept-edits mode: file edits auto-approved (shift+tab to cycle)",
                "Best-of-N mode: parallel arms, /model to pick models (shift+tab to cycle)",
            ],
            allowsContextDividerInBottomRule: true,
            busyFooterBelowHints: ["esc to cancel"],
            usesMediaSummary: true
        )
    }

    public nonisolated var sessionRenameCommand: AgentSessionRenameCommand {
        .inline("/rename")
    }

    public nonisolated var workflowCLIVersionSupport: String? {
        Self.supportedCLIVersions
    }

    public nonisolated func supportsWorkflowCLI(_ version: String) -> Bool {
        Self.supportedVersion(version) != nil
    }

    static func supportedVersion(_ output: String) -> String? {
        output.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of: /(?:agy\s+)?(1\.[56]\.[0-9]+)/).map { String($0.output.1) }
    }

    static func parsedSemver(_ output: String) -> String? {
        output.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of: /(?:agy\s+)?([1-9][0-9]*\.[0-9]+\.[0-9]+)/).map { String($0.output.1) }
    }

    static func usesStandalone16Mode(_ version: String) -> Bool {
        VersionCompatibility.compare(version, "1.6.0") != .orderedAscending
    }

    /// Non-blocking version check (`R15`): safe on `@MainActor`. Admits 1.5/1.6
    /// statically or a newer `>= 1.6.0` executable already proven in cache.
    nonisolated static func supportsVerifiedRuntimeVersionCached(
        _ version: String,
        executable: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if supportedVersion(version) != nil {
            return true
        }
        guard let newer = parsedSemver(version), usesStandalone16Mode(newer) else {
            return false
        }
        #if os(macOS)
            @Dependency(AntigravityAccountProbeClient.self) var probe
            return probe.isIsolatedNewerVersionCached(executable, environment)
        #else
            return false
        #endif
    }

    /// Async version check (`R13`, `R15`): runs empirical isolation probing off
    /// the calling actor/main thread via `Task.detached` when not yet cached.
    nonisolated static func supportsVerifiedRuntimeVersionAsync(
        _ version: String,
        executable: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> Bool {
        if supportedVersion(version) != nil {
            return true
        }
        guard let newer = parsedSemver(version), usesStandalone16Mode(newer) else {
            return false
        }
        #if os(macOS)
            @Dependency(AntigravityAccountProbeClient.self) var probe
            if probe.isIsolatedNewerVersionCached(executable, environment) {
                return true
            }
            let check = probe.supportsIsolatedNewerVersion
            return await Task.detached(priority: .userInitiated) {
                check(executable, environment)
            }.value
        #else
            return false
        #endif
    }

    func verifiedCLIVersion(
        _ executable: String,
        environment: [String: String] = [:],
        requireManagedIsolation: Bool = false,
        requireIsolationOn16: Bool = false
    ) async throws -> String {
        @Dependency(ProcessRunner.self) var process
        @Dependency(LoginShellPath.self) var loginShellPath
        var environment = environment
        environment["TMUX_PANE"] = ""
        // R09 sibling: Match `ProcessRunner.run`'s effective PATH (`LoginShellPath`
        // when `environment["PATH"]` is not explicitly overridden).
        let pathEnv = environment["PATH"]
            ?? ProcessRunner.effectivePath(
                resolved: loginShellPath.resolve(),
                inherited: ProcessInfo.processInfo.environment["PATH"]
            )
        let beforeStamp = VerifiedCLIVersionStamp.read(executable, pathEnv: pathEnv)

        if let beforeStamp, let cached = verifiedCLIVersionCache[beforeStamp] {
            if Self.supportedVersion(cached) != nil {
                if requireManagedIsolation || (requireIsolationOn16 && Self.usesStandalone16Mode(cached)) {
                    #if os(macOS)
                        try accountProbe.verifyManagedIsolation(executable, environment)
                    #endif
                }
                return cached
            }
            #if os(macOS)
                if accountProbe.supportsIsolatedNewerVersion(executable, environment) {
                    if requireManagedIsolation || requireIsolationOn16 {
                        try accountProbe.verifyManagedIsolation(executable, environment)
                    }
                    return cached
                }
            #endif
            verifiedCLIVersionCache.removeValue(forKey: beforeStamp)
        }

        let check = try await process.run(executable, ["--version"], environment, 10)
        guard check.isSuccess else {
            throw AgentResumeConfigurationError("Could not verify the Antigravity CLI executable (exit status \(check.exitCode)).")
        }
        func cacheVerified(_ version: String) {
            guard let beforeStamp,
                  VerifiedCLIVersionStamp.read(executable, pathEnv: pathEnv) == beforeStamp else {
                return
            }
            if verifiedCLIVersionCache.count >= 16 {
                verifiedCLIVersionCache.removeAll(keepingCapacity: true)
            }
            verifiedCLIVersionCache[beforeStamp] = version
        }
        if let version = Self.supportedVersion(check.stdoutString) {
            if requireManagedIsolation || (requireIsolationOn16 && Self.usesStandalone16Mode(version)) {
                #if os(macOS)
                    try accountProbe.verifyManagedIsolation(executable, environment)
                #endif
            }
            cacheVerified(version)
            return version
        }
        // Supplementary decision #2: allow newer agy releases (>= 1.6.0) ONLY
        // when empirical managed directory + file-token isolation succeeds.
        if let newer = Self.parsedSemver(check.stdoutString),
           VersionCompatibility.compare(newer, "1.6.0") != .orderedAscending {
            #if os(macOS)
                if accountProbe.supportsIsolatedNewerVersion(executable, environment) {
                    if requireManagedIsolation || requireIsolationOn16 {
                        try accountProbe.verifyManagedIsolation(executable, environment)
                    }
                    cacheVerified(newer)
                    return newer
                }
            #endif
        }
        let found = check.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        throw AgentResumeConfigurationError("Unsupported Antigravity CLI version: \(found.isEmpty ? "unknown" : String(found.prefix(128))). Supported versions: \(Self.supportedCLIVersions).")
    }

    static func standaloneArguments(_ arguments: [String], version: String) throws -> [String] {
        let arguments = try AgentResumeArguments.capture(arguments, values: resumeValues, flags: resumeFlags, ignoredValues: ["--gemini_dir"], ignoredFlags: ["--no-server"])
        let is16OrNewer = usesStandalone16Mode(version)
        var options = arguments[...], settings: [String: Any] = [:], remaining: [String] = []
        var hasAgentViewSetting = false
        while let key = options.popFirst() {
            if resumeFlags.contains(key) {
                remaining.append(key)
                continue
            }
            guard let value = options.popFirst() else { break }
            if key == "--settings" {
                guard let values = safeInlineSettings(value, allowCustomModels: true) else {
                    throw AgentResumeConfigurationError("Custom Antigravity settings must be managed in its terminal.")
                }
                hasAgentViewSetting = hasAgentViewSetting || values["agentViewOnStart"] != nil
                settings.merge(values) { _, latest in latest }
            } else {
                remaining += [key, value]
            }
        }
        if !is16OrNewer, !hasAgentViewSetting {
            return arguments
        }
        // Agent View can still open with --no-server. Keep one conversation UI
        // per managed process, and remove this 1.6-only setting on downgrade.
        settings["agentViewOnStart"] = is16OrNewer ? false : nil
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        let inline = settings.isEmpty ? [] : ["--settings", String(decoding: data, as: UTF8.self)]
        return (is16OrNewer ? ["--no-server"] : []) + inline + remaining
    }

    /// Explicit manual workspace recovery guarantees safe standalone and display
    /// settings even when the source process lacked verified launch flags.
    static func standaloneManualArguments(_ arguments: [String], version: String) throws -> [String] {
        let captured = try Self.capture(arguments)
        let is16 = version.hasPrefix("1.6.")
        var options = captured[...], settings: [String: Any] = [:], remaining: [String] = []
        while let key = options.popFirst() {
            if resumeFlags.contains(key) {
                if key != "--no-server" {
                    remaining.append(key)
                }
                continue
            }
            guard let value = options.popFirst() else { break }
            if key == "--settings" {
                guard let values = safeInlineSettings(value) else {
                    throw AgentResumeConfigurationError("Custom Antigravity settings must be managed in its terminal.", blocksManualResume: true)
                }
                settings.merge(values) { _, latest in latest }
            } else {
                remaining += [key, value]
            }
        }
        settings["altScreenMode"] = "always"
        settings["showFeedbackSurvey"] = false
        settings["agentViewOnStart"] = is16 ? false : nil
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        guard let inline = String(bytes: data, encoding: .utf8) else {
            throw AgentResumeConfigurationError("Could not encode Antigravity startup settings.", blocksManualResume: true)
        }
        return (is16 ? ["--no-server"] : []) + ["--settings", inline] + remaining
    }

    public nonisolated func isSkippableRetryFeedback(_ lines: [String]) -> Bool {
        // The rating menu replaces the composer. Never match a survey copied into
        // the transcript above a newer prompt, dialog or draft.
        let rows = lines.suffix(12).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard
            let footer = rows.last, footer == "? for shortcuts" || footer.hasPrefix("? for shortcuts "),
            let error = rows.lastIndex(where: { $0.hasPrefix("Error ID: ") }),
            let id = rows[error].wholeMatch(of: #/Error ID: ([\da-fA-F-]{36})-\d+/#),
            UUID(uuidString: String(id.output.1)) != nil else { return false }
        let survey = rows.dropFirst(error + 1).dropLast().joined()
        let expected = "How's the CLI experience so far? Help us improve: [1] Good [2] Fine [3] Bad [0] Skip"
        return survey.filter { !$0.isWhitespace } == expected.filter { !$0.isWhitespace }
    }

    public nonisolated func promptAction(in lines: [String], directory: String) -> AgentPromptAction? {
        if isSkippableRetryFeedback(lines) {
            return .skipFeedback
        }
        if isStartupFolderTrust(lines, directory: directory) {
            return .trustFolder
        }
        return nil
    }

    public nonisolated func workflowTranscript(conversationID: String, nativeTurnID: String, prompt: String, candidate: String) -> any AgentWorkflowTranscriptParser {
        AntigravityWorkflowTranscript(nativeTurnID: nativeTurnID, candidate: candidate)
    }
}

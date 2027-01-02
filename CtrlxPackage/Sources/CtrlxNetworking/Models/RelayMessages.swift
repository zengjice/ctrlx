import Foundation

// MARK: - Peer Handshake

/// First encrypted message each peer sends to its partner after E2EE is
/// established. Carries version info used for compatibility gating without
/// involving the relay server.
public struct PeerHelloMessage: Codable, Sendable {
    /// Marketing version of the sending peer (e.g. "1.23").
    public let appVersion: String

    /// Minimum partner version the sending peer is willing to talk to.
    public let minRequiredPartnerVersion: String

    public let relayTransportVersion: Int?
    public let maxRelayTransportChunkBytes: Int?
    public let supportsBinaryAttachments: Bool?
    public let quickPhraseSync: QuickPhraseSyncOffer?
    public let supportsStableAgentNotifications: Bool?
    public let supportsEgressGateway: Bool?
    public let supportsEgressClient: Bool?

    public init(
        appVersion: String,
        minRequiredPartnerVersion: String,
        quickPhraseSync: QuickPhraseSyncOffer? = nil,
        supportsStableAgentNotifications: Bool? = true,
        relayTransportVersion: Int? = RelayTransportFrame.version,
        maxRelayTransportChunkBytes: Int? = RelayTransportConfig.maximumChunkBytes,
        supportsBinaryAttachments: Bool? = true,
        supportsEgressGateway: Bool? = nil,
        supportsEgressClient: Bool? = nil
    ) {
        self.relayTransportVersion = relayTransportVersion
        self.maxRelayTransportChunkBytes = maxRelayTransportChunkBytes
        self.supportsBinaryAttachments = supportsBinaryAttachments
        self.appVersion = appVersion
        self.minRequiredPartnerVersion = minRequiredPartnerVersion
        self.quickPhraseSync = quickPhraseSync
        self.supportsStableAgentNotifications = supportsStableAgentNotifications
        self.supportsEgressGateway = supportsEgressGateway
        self.supportsEgressClient = supportsEgressClient
    }
}

// MARK: - Session State

/// Complete session state for sync between host and viewer
public struct SessionStateMessage: Codable, Sendable {
    public let independentResources: IndependentResourceCatalog?
    public let supportsResourceAuthorization: Bool?
    /// Additive capability advertised by Hosts that persist and echo `ResourceTabRequest.sourceRoomID`
    /// on created Files, Browser, and Simulator tabs for unified Room attribution.
    public let supportsResourceRoomAttribution: Bool?
    public let pairId: String
    /// Absent on older Hosts. Presence enables persistent workspace references.
    public let workspaceIdentity: WorkspaceIdentityScope?
    /// True only when paneStates matches a complete, successful tmux discovery.
    /// Absent on older Hosts; absence cannot confirm terminal closure.
    public let hasAuthoritativePaneSnapshot: Bool?
    public let supportsWorkspaceInputIdentity: Bool?
    public let supportsTerminalStreamIdentity: Bool?
    public let supportsGuardedTerminalTabClose: Bool?
    public let supportsConditionalMarkHandled: Bool?
    /// Unified per-pane state keyed by pane ID
    public let paneStates: [String: PaneState]
    /// Discovered agent projects on the host (each tagged by `pluginID`).
    /// Carries the merged per-plugin project lists pushed via `host.setProjects`
    /// (spec §7.2 — the project list rides this existing message).
    public let agentProjects: [AgentProject]?
    /// The host's home directory path (e.g., "/Users/gustavo" or "/home/gustavo")
    public let homeDirectory: String

    /// Cross-session cost/usage rollup for this host (issue #598, part B).
    /// Optional so an older host that doesn't compute it — or an older viewer
    /// that doesn't read it — degrades gracefully (it just rides the existing
    /// snapshot, like `agentProjects`).
    public let usageOverview: UsageOverview?

    /// The Host's sidebar sort mode (`SidebarSortMode.rawValue`), retained for
    /// older viewers that mirror it. Current iOS uses its own activity-first
    /// rule. An optional string keeps unknown future modes decodable.
    public let sidebarSortMode: String?

    /// Host-owned terminal-window layouts keyed by tmux session name. This is
    /// deliberately narrower than the workbench: auxiliary tab catalogs are
    /// shared separately; placement, selection and scroll stay client-local.
    public let sharedTerminalLayouts: [String: SharedTerminalLayout]?
    public let agentTabMoves: AgentTabMoveCatalog?
    public let sessionTabLayouts: [UUID: RoomTabLayout]?
    /// Presence advertises Host-owned Room notes; changes invalidate open lists.
    public let roomNotesRevision: UUID?
    public let supportsRoomNoteImages: Bool?
    public let supportsRoomNoteCompletion: Bool?
    public let supportsRoomNoteStatus: Bool?
    public let supportsRoomNoteDates: Bool?
    public let supportsRoomNotePinning: Bool?
    public let supportsRoomNoteSync: Bool?
    public let supportsRoomNoteCatalog: Bool?
    /// nil on older Hosts; published once per repository, rather than per pane.
    public let worktreeRepositories: [RepositoryWorktreeStatus]?
    /// Absent on older hosts: viewers retain manual entry and send no lookup.
    public let supportsDirectoryBrowsing: Bool?
    public let supportsDirectoryCreation: Bool?
    public let supportsSessionWorktrees: Bool?
    /// Older Hosts reject unknown commands; Viewers expose remote Pin only when advertised.
    public let supportsSessionPinning: Bool?
    public let supportsFileBrowsing: Bool?
    public let supportsPaneFiles: Bool?
    private let legacyFileTabs: [HostFileTab]?
    public let supportsFileDownloads: Bool?
    public let fileDownloadChunkBytes: Int?
    public let fileRequestConcurrencyLimit: Int?
    public let supportsFileUploads: Bool?
    public let supportsMarkdownEditing: Bool?
    public let supportsRepositoryFileLinks: Bool?
    /// Older hosts only create shells; viewers must not send an agent request
    /// until this capability is explicitly advertised.
    public let supportsAgentWindowLaunch: Bool?
    public let supportsAgentFork: Bool?
    public let supportsAgentForkInheritance: Bool?
    public let supportsAgentHandoff: Bool?
    public let supportsSameAgentContextFork: Bool?
    /// Older Hosts ignore native Fork model policy / model / effort overrides,
    /// so Viewers only expose custom Fork model controls after this is advertised.
    public let supportsAgentForkModelCustomization: Bool?
    /// Optional per-plugin list of agents whose native Fork supports model &
    /// reasoning effort customization (D07). Older Hosts that advertise only
    /// `supportsAgentForkModelCustomization: true` default to Codex & Claude Code.
    public let agentForkModelCustomizationPluginIDs: [String]?
    public let supportsAgentRestart: Bool?
    public let supportsAgentLogout: Bool?
    /// Older Hosts ignore a Fork's target directory, so Viewers only expose it
    /// after this capability is advertised.
    public let supportsAgentForkDirectory: Bool?
    /// Clipboard paste is acknowledged and serialized with keyboard input.
    public let supportsTerminalPaste: Bool?
    public let supportsCodexQuestionAcknowledgement: Bool?
    /// Explicit fit preserves the Host window's pane topology and proportions.
    public let supportsTerminalFit: Bool?
    public let supportsPaneSplitSizing: Bool?
    public let supportsWorkspaceClipboard: Bool?
    public let supportsBrowserAudio: Bool?
    public let supportsBrowserSharing: Bool?
    public let supportsBrowserBookmarks: Bool?
    public let supportsBrowserExtensions: Bool?
    public let supportsPaneBrowser: Bool?
    /// A stale browser input from an older Host leaves an unfinished pointer
    /// press behind. New Viewers retain the lease only when cleanup is explicit.
    public let supportsBrowserStalePointerCleanup: Bool?
    public let supportsAgentImageInput: Bool?
    private let legacyBrowserTabs: [RemoteBrowserTab]?
    public let supportsSimulatorViewing: Bool?
    public let supportsPaneSimulator: Bool?
    /// Older Hosts ignore OpenPaneSimulator's explicit "new" request.
    public let supportsPaneSimulatorCreation: Bool?
    public let supportsSimulatorClosing: Bool?
    public let supportsAgentHookTrust: Bool?
    public let supportsAgentModelControls: Bool?
    /// Control-plane protocol version (2+ enables target-bound rename/sync and strict conversation binding).
    public let agentControlProtocolVersion: Int?
    /// Presence advertises shared shortcut editing. Keys are persistent window IDs in workspaceIdentity.
    public let agentModelShortcuts: [UUID: AgentModelShortcutPreferences]?
    public let supportsDashboard: Bool?
    public let agentWorkflowVersion: Int?
    public let agentScheduleVersion: Int?
    public let orbieChatVersion: Int?
    public let agentChatVersion: Int?
    public let orbieChatTargets: [OrbieChatTarget]?
    public let workflowAgentPluginIDs: [String]?
    private let legacySimulatorTabs: [RemoteSimulatorTab]?
    /// Host supports inspecting and installing a macOS CtrlX app update.
    public let supportsCtrlXAppUpdate: Bool?
    /// Host accepts a Viewer-triggered refresh of its app update feed.
    public let supportsCtrlXAppUpdateCheck: Bool?
    /// Latest Host-owned update state. Absent on older Hosts.
    public let ctrlXAppUpdate: CtrlXAppUpdateState?
    public let supportsRemotePaneCapture: Bool?
    public let supportsRemoteSessionSelect: Bool?
    public let supportsSessionCreateIfMissing: Bool?
    public let supportsExtendedRemoteLaunch: Bool?
    public let supportsRepositoryFileQuery: Bool?
    public let supportsFileTabInitialDirectory: Bool?
    public let supportsWorkflowStartAttachmentMerge: Bool?
    public let supportsWorkflowStartNotify: Bool?
    /// Host accepts bulk acknowledgement of unread completed workflows up to a
    /// snapshot watermark sequence. Optional for wire compatibility with older Hosts.
    public let supportsAcknowledgeCompletedWorkflows: Bool?
    public let supportsWorkflowDirectoryGuard: Bool?
    /// Unread completed workflow runs on this Host. Optional for wire compatibility with older Hosts.
    public let unreadCompletedWorkflows: [AgentWorkflowCompletedAlert]?
    /// Total unread completed workflow count when larger than `unreadCompletedWorkflows`
    /// after applying snapshot byte/count budgets. Optional for wire compatibility.
    public let unreadCompletedWorkflowCount: Int?
    /// Exact Host-assigned completion sequence watermark covered by this snapshot's
    /// unread completed workflows (including count-only snapshots). Absent when
    /// there are no unread completed workflows or on older Hosts.
    public let unreadCompletedWorkflowWatermark: UInt64?
    public let supportsArchivedAgents: Bool?
    public let archivedAgentsRevision: UUID?
    /// Host supports self-hosted Primary Host `ManageWorkspaceRooms` E2EE storage.
    public let supportsWorkspaceRooms: Bool?
    /// Monotonic revision of Host-local Rooms (self-hosted open mode invalidation).
    public let workspaceRoomsRevision: Int?
    /// Independent Room / cross-Host workflow capability version (preserving v16 single-Host wire).
    public let roomWorkflowProtocolVersion: Int?
    /// Host supports cross-Host read-only remote workflow model & effort lookup.
    public let supportsRemoteWorkflowModels: Bool?
    /// Host supports built-in read-only workflow presets (with start-time options & Room selection),
    /// Fork auto-create, and automatic tab recycling without archiving.
    public let supportsWorkflowEnhancements: Bool?
    /// Host supports built-in preset acceptance testing (Design/Verify test cases + return-to-loop).
    public let supportsWorkflowAcceptance: Bool?
    /// Host atomically enforces required `startRoomID` on new workflow starts while validating
    /// full `existingStart` idempotency for legacy room-less replays.
    public let supportsRequiredStartRoomID: Bool?
    /// Host supports built-in workflow start-time `maximumRounds` preset option.
    public let supportsPresetMaxRounds: Bool?

    public var fileTabs: [HostFileTab]? {
        guard legacyFileTabs != nil || independentResources != nil else { return nil }
        return (legacyFileTabs ?? []) + (independentResources?.files ?? [])
    }

    public var browserTabs: [RemoteBrowserTab]? {
        guard legacyBrowserTabs != nil || independentResources != nil else { return nil }
        return (legacyBrowserTabs ?? []) + (independentResources?.browsers ?? [])
    }

    public var simulatorTabs: [RemoteSimulatorTab]? {
        guard legacySimulatorTabs != nil || independentResources != nil else { return nil }
        return (legacySimulatorTabs ?? []) + (independentResources?.simulators ?? [])
    }

    private enum CodingKeys: String, CodingKey {
        case independentResources
        case supportsResourceAuthorization
        case supportsResourceRoomAttribution
        case pairId
        case workspaceIdentity
        case hasAuthoritativePaneSnapshot
        case supportsWorkspaceInputIdentity
        case supportsTerminalStreamIdentity
        case supportsGuardedTerminalTabClose
        case supportsConditionalMarkHandled
        case paneStates
        case agentProjects
        case homeDirectory
        case usageOverview
        case sidebarSortMode
        case sharedTerminalLayouts
        case agentTabMoves
        case sessionTabLayouts
        case roomNotesRevision
        case supportsRoomNoteImages
        case supportsRoomNoteCompletion
        case supportsRoomNoteStatus
        case supportsRoomNoteDates
        case supportsRoomNotePinning
        case supportsRoomNoteSync
        case supportsRoomNoteCatalog
        case worktreeRepositories
        case supportsDirectoryBrowsing
        case supportsDirectoryCreation
        case supportsSessionWorktrees
        case supportsSessionPinning
        case supportsFileBrowsing
        case supportsPaneFiles
        case legacyFileTabs = "fileTabs"
        case supportsFileDownloads
        case fileDownloadChunkBytes
        case fileRequestConcurrencyLimit
        case supportsFileUploads
        case supportsMarkdownEditing
        case supportsRepositoryFileLinks
        case supportsAgentWindowLaunch
        case supportsAgentFork
        case supportsAgentForkInheritance
        case supportsAgentHandoff
        case supportsSameAgentContextFork
        case supportsAgentForkModelCustomization
        case agentForkModelCustomizationPluginIDs
        case supportsAgentRestart
        case supportsAgentLogout
        case supportsAgentForkDirectory
        case supportsTerminalPaste
        case supportsCodexQuestionAcknowledgement
        case supportsTerminalFit
        case supportsPaneSplitSizing
        case supportsWorkspaceClipboard
        case supportsBrowserAudio
        case supportsBrowserSharing
        case supportsBrowserBookmarks
        case supportsBrowserExtensions
        case supportsPaneBrowser
        case supportsBrowserStalePointerCleanup
        case supportsAgentImageInput
        case legacyBrowserTabs = "browserTabs"
        case supportsSimulatorViewing
        case supportsPaneSimulator
        case supportsPaneSimulatorCreation
        case supportsSimulatorClosing
        case supportsAgentHookTrust
        case supportsAgentModelControls
        case agentControlProtocolVersion
        case agentModelShortcuts
        case supportsDashboard
        case agentWorkflowVersion
        case agentScheduleVersion
        case orbieChatVersion
        case agentChatVersion
        case orbieChatTargets
        case workflowAgentPluginIDs
        case legacySimulatorTabs = "simulatorTabs"
        case supportsCtrlXAppUpdate
        case supportsCtrlXAppUpdateCheck
        case ctrlXAppUpdate
        case supportsRemotePaneCapture
        case supportsRemoteSessionSelect
        case supportsSessionCreateIfMissing
        case supportsExtendedRemoteLaunch
        case supportsRepositoryFileQuery
        case supportsFileTabInitialDirectory
        case supportsWorkflowStartAttachmentMerge
        case supportsWorkflowStartNotify
        case supportsAcknowledgeCompletedWorkflows
        case supportsWorkflowDirectoryGuard
        case unreadCompletedWorkflows
        case unreadCompletedWorkflowCount
        case unreadCompletedWorkflowWatermark
        case supportsArchivedAgents
        case archivedAgentsRevision
        case supportsWorkspaceRooms
        case workspaceRoomsRevision
        case roomWorkflowProtocolVersion
        case supportsRemoteWorkflowModels
        case supportsWorkflowEnhancements
        case supportsWorkflowAcceptance
        case supportsRequiredStartRoomID
        case supportsPresetMaxRounds
    }

    public init(
        pairId: String,
        paneStates: [String: PaneState],
        agentProjects: [AgentProject]? = nil,
        homeDirectory: String = "",
        usageOverview: UsageOverview? = nil,
        sidebarSortMode: String? = nil,
        sharedTerminalLayouts: [String: SharedTerminalLayout]? = nil,
        worktreeRepositories: [RepositoryWorktreeStatus]? = nil,
        supportsDirectoryBrowsing: Bool? = nil,
        supportsDirectoryCreation: Bool? = nil,
        supportsSessionWorktrees: Bool? = nil,
        supportsSessionPinning: Bool? = nil,
        supportsAgentWindowLaunch: Bool? = nil,
        supportsAgentFork: Bool? = nil,
        supportsAgentForkInheritance: Bool? = nil,
        supportsAgentHandoff: Bool? = nil,
        supportsSameAgentContextFork: Bool? = nil,
        supportsAgentForkModelCustomization: Bool? = nil,
        agentForkModelCustomizationPluginIDs: [String]? = nil,
        supportsAgentRestart: Bool? = nil,
        supportsAgentLogout: Bool? = nil,
        supportsAgentForkDirectory: Bool? = nil,
        supportsTerminalPaste: Bool? = nil,
        supportsCodexQuestionAcknowledgement: Bool? = nil,
        supportsTerminalFit: Bool? = nil,
        supportsPaneSplitSizing: Bool? = nil,
        supportsFileBrowsing: Bool? = nil,
        supportsFileDownloads: Bool? = nil,
        fileDownloadChunkBytes: Int? = nil,
        fileRequestConcurrencyLimit: Int? = nil,
        supportsFileUploads: Bool? = nil,
        supportsMarkdownEditing: Bool? = nil,
        supportsRepositoryFileLinks: Bool? = nil,
        supportsWorkspaceClipboard: Bool? = nil,
        supportsBrowserAudio: Bool? = nil,
        supportsBrowserSharing: Bool? = nil,
        supportsBrowserBookmarks: Bool? = nil,
        supportsBrowserExtensions: Bool? = nil,
        supportsPaneBrowser: Bool? = nil,
        supportsBrowserStalePointerCleanup: Bool? = nil,
        supportsAgentImageInput: Bool? = nil,
        browserTabs: [RemoteBrowserTab]? = nil,
        supportsSimulatorViewing: Bool? = nil,
        supportsPaneSimulator: Bool? = nil,
        supportsPaneSimulatorCreation: Bool? = nil,
        supportsSimulatorClosing: Bool? = nil,
        supportsAgentHookTrust: Bool? = nil,
        supportsAgentModelControls: Bool? = nil,
        agentControlProtocolVersion: Int? = nil,
        agentModelShortcuts: [UUID: AgentModelShortcutPreferences]? = nil,
        supportsDashboard: Bool? = nil,
        agentWorkflowVersion: Int? = nil,
        agentScheduleVersion: Int? = nil,
        orbieChatVersion: Int? = nil,
        agentChatVersion: Int? = nil,
        orbieChatTargets: [OrbieChatTarget]? = nil,
        workflowAgentPluginIDs: [String]? = nil,
        simulatorTabs: [RemoteSimulatorTab]? = nil,
        supportsPaneFiles: Bool? = nil, fileTabs: [HostFileTab]? = nil,
        workspaceIdentity: WorkspaceIdentityScope? = nil,
        hasAuthoritativePaneSnapshot: Bool? = nil,
        supportsWorkspaceInputIdentity: Bool? = nil,
        supportsTerminalStreamIdentity: Bool? = nil,
        supportsGuardedTerminalTabClose: Bool? = nil,
        supportsConditionalMarkHandled: Bool? = nil,
        supportsCtrlXAppUpdate: Bool? = nil,
        supportsCtrlXAppUpdateCheck: Bool? = nil,
        ctrlXAppUpdate: CtrlXAppUpdateState? = nil,
        independentResources: IndependentResourceCatalog? = nil,
        supportsResourceAuthorization: Bool? = nil,
        supportsResourceRoomAttribution: Bool? = nil,
        agentTabMoves: AgentTabMoveCatalog? = nil,
        sessionTabLayouts: [UUID: RoomTabLayout]? = nil,
        roomNotesRevision: UUID? = nil,
        supportsRoomNoteImages: Bool? = nil,
        supportsRoomNoteCompletion: Bool? = nil,
        supportsRoomNoteStatus: Bool? = nil,
        supportsRoomNoteDates: Bool? = nil,
        supportsRoomNotePinning: Bool? = nil,
        supportsRoomNoteSync: Bool? = nil,
        supportsRoomNoteCatalog: Bool? = nil,
        supportsRemotePaneCapture: Bool? = nil,
        supportsRemoteSessionSelect: Bool? = nil,
        supportsSessionCreateIfMissing: Bool? = nil,
        supportsExtendedRemoteLaunch: Bool? = nil,
        supportsRepositoryFileQuery: Bool? = nil,
        supportsFileTabInitialDirectory: Bool? = nil,
        supportsWorkflowStartAttachmentMerge: Bool? = nil,
        supportsWorkflowStartNotify: Bool? = nil,
        supportsAcknowledgeCompletedWorkflows: Bool? = nil,
        supportsWorkflowDirectoryGuard: Bool? = nil,
        unreadCompletedWorkflows: [AgentWorkflowCompletedAlert]? = nil,
        unreadCompletedWorkflowCount: Int? = nil,
        unreadCompletedWorkflowWatermark: UInt64? = nil,
        supportsArchivedAgents: Bool? = nil,
        archivedAgentsRevision: UUID? = nil,
        supportsWorkspaceRooms: Bool? = nil,
        workspaceRoomsRevision: Int? = nil,
        roomWorkflowProtocolVersion: Int? = nil,
        supportsRemoteWorkflowModels: Bool? = nil,
        supportsWorkflowEnhancements: Bool? = nil,
        supportsWorkflowAcceptance: Bool? = nil,
        supportsRequiredStartRoomID: Bool? = nil,
        supportsPresetMaxRounds: Bool? = nil
    ) {
        self.independentResources = independentResources
        self.supportsResourceAuthorization = supportsResourceAuthorization
        self.supportsResourceRoomAttribution = supportsResourceRoomAttribution
        self.pairId = pairId
        self.workspaceIdentity = workspaceIdentity
        self.hasAuthoritativePaneSnapshot = hasAuthoritativePaneSnapshot
        self.supportsWorkspaceInputIdentity = supportsWorkspaceInputIdentity
        self.supportsTerminalStreamIdentity = supportsTerminalStreamIdentity
        self.supportsGuardedTerminalTabClose = supportsGuardedTerminalTabClose
        self.supportsConditionalMarkHandled = supportsConditionalMarkHandled
        self.paneStates = paneStates
        self.agentProjects = agentProjects
        self.homeDirectory = homeDirectory
        self.usageOverview = usageOverview
        self.sidebarSortMode = sidebarSortMode
        self.sharedTerminalLayouts = sharedTerminalLayouts
        self.roomNotesRevision = roomNotesRevision
        self.supportsRoomNoteImages = supportsRoomNoteImages
        self.supportsRoomNoteCompletion = supportsRoomNoteCompletion
        self.supportsRoomNoteStatus = supportsRoomNoteStatus
        self.supportsRoomNoteDates = supportsRoomNoteDates
        self.supportsRoomNotePinning = supportsRoomNotePinning
        self.supportsRoomNoteSync = supportsRoomNoteSync
        self.supportsRoomNoteCatalog = supportsRoomNoteCatalog
        self.agentTabMoves = agentTabMoves
        self.sessionTabLayouts = sessionTabLayouts
        self.worktreeRepositories = worktreeRepositories
        self.supportsDirectoryBrowsing = supportsDirectoryBrowsing
        self.supportsDirectoryCreation = supportsDirectoryCreation
        self.supportsSessionWorktrees = supportsSessionWorktrees
        self.supportsSessionPinning = supportsSessionPinning
        self.supportsFileBrowsing = supportsFileBrowsing
        self.supportsPaneFiles = supportsPaneFiles
        self.legacyFileTabs = fileTabs
        self.supportsFileDownloads = supportsFileDownloads
        self.fileDownloadChunkBytes = fileDownloadChunkBytes
        self.fileRequestConcurrencyLimit = fileRequestConcurrencyLimit
        self.supportsFileUploads = supportsFileUploads
        self.supportsMarkdownEditing = supportsMarkdownEditing
        self.supportsRepositoryFileLinks = supportsRepositoryFileLinks
        self.supportsAgentWindowLaunch = supportsAgentWindowLaunch
        self.supportsAgentFork = supportsAgentFork
        self.supportsAgentForkInheritance = supportsAgentForkInheritance
        self.supportsAgentHandoff = supportsAgentHandoff
        self.supportsSameAgentContextFork = supportsSameAgentContextFork
        self.supportsAgentForkModelCustomization = supportsAgentForkModelCustomization
        self.agentForkModelCustomizationPluginIDs = agentForkModelCustomizationPluginIDs
        self.supportsAgentRestart = supportsAgentRestart
        self.supportsAgentLogout = supportsAgentLogout
        self.supportsAgentForkDirectory = supportsAgentForkDirectory
        self.supportsTerminalPaste = supportsTerminalPaste
        self.supportsCodexQuestionAcknowledgement = supportsCodexQuestionAcknowledgement
        self.supportsTerminalFit = supportsTerminalFit
        self.supportsPaneSplitSizing = supportsPaneSplitSizing
        self.supportsWorkspaceClipboard = supportsWorkspaceClipboard
        self.supportsBrowserAudio = supportsBrowserAudio
        self.supportsBrowserSharing = supportsBrowserSharing
        self.supportsBrowserBookmarks = supportsBrowserBookmarks
        self.supportsBrowserExtensions = supportsBrowserExtensions
        self.supportsPaneBrowser = supportsPaneBrowser
        self.supportsBrowserStalePointerCleanup = supportsBrowserStalePointerCleanup
        self.supportsAgentImageInput = supportsAgentImageInput
        self.legacyBrowserTabs = browserTabs
        self.supportsSimulatorViewing = supportsSimulatorViewing
        self.supportsPaneSimulator = supportsPaneSimulator
        self.supportsPaneSimulatorCreation = supportsPaneSimulatorCreation
        self.supportsSimulatorClosing = supportsSimulatorClosing
        self.supportsAgentHookTrust = supportsAgentHookTrust
        self.supportsAgentModelControls = supportsAgentModelControls
        self.agentControlProtocolVersion = agentControlProtocolVersion
        self.agentModelShortcuts = agentModelShortcuts
        self.supportsDashboard = supportsDashboard
        self.agentWorkflowVersion = agentWorkflowVersion
        self.agentScheduleVersion = agentScheduleVersion
        self.orbieChatVersion = orbieChatVersion
        self.agentChatVersion = agentChatVersion
        self.orbieChatTargets = orbieChatTargets
        self.workflowAgentPluginIDs = workflowAgentPluginIDs
        self.legacySimulatorTabs = simulatorTabs
        self.supportsCtrlXAppUpdate = supportsCtrlXAppUpdate
        self.supportsCtrlXAppUpdateCheck = supportsCtrlXAppUpdateCheck
        self.ctrlXAppUpdate = ctrlXAppUpdate
        self.supportsRemotePaneCapture = supportsRemotePaneCapture
        self.supportsRemoteSessionSelect = supportsRemoteSessionSelect
        self.supportsSessionCreateIfMissing = supportsSessionCreateIfMissing
        self.supportsExtendedRemoteLaunch = supportsExtendedRemoteLaunch
        self.supportsRepositoryFileQuery = supportsRepositoryFileQuery
        self.supportsFileTabInitialDirectory = supportsFileTabInitialDirectory
        self.supportsWorkflowStartAttachmentMerge = supportsWorkflowStartAttachmentMerge
        self.supportsWorkflowStartNotify = supportsWorkflowStartNotify
        self.supportsAcknowledgeCompletedWorkflows = supportsAcknowledgeCompletedWorkflows
        self.supportsWorkflowDirectoryGuard = supportsWorkflowDirectoryGuard
        self.unreadCompletedWorkflows = unreadCompletedWorkflows
        self.unreadCompletedWorkflowCount = unreadCompletedWorkflowCount
        self.unreadCompletedWorkflowWatermark = unreadCompletedWorkflowWatermark
        self.supportsArchivedAgents = supportsArchivedAgents
        self.archivedAgentsRevision = archivedAgentsRevision
        self.supportsWorkspaceRooms = supportsWorkspaceRooms
        self.workspaceRoomsRevision = workspaceRoomsRevision
        self.roomWorkflowProtocolVersion = roomWorkflowProtocolVersion
        self.supportsRemoteWorkflowModels = supportsRemoteWorkflowModels
        self.supportsWorkflowEnhancements = supportsWorkflowEnhancements
        self.supportsWorkflowAcceptance = supportsWorkflowAcceptance
        self.supportsRequiredStartRoomID = supportsRequiredStartRoomID
        self.supportsPresetMaxRounds = supportsPresetMaxRounds
    }

    /// Returns a copy with the `pairId` replaced. Centralises the per-connection
    /// rebuild so adding a new field can only forget to forward it in one place
    /// (here) — call sites can't silently drop fields by reconstructing the
    /// initialiser from memory.
    public func withPairId(_ pairId: String) -> SessionStateMessage {
        copy(
            pairId: pairId,
            unreadCompletedWorkflows: unreadCompletedWorkflows,
            unreadCompletedWorkflowCount: unreadCompletedWorkflowCount,
            unreadCompletedWorkflowWatermark: unreadCompletedWorkflowWatermark
        )
    }

    /// Bounds `unreadCompletedWorkflows` to fit within both the per-field budget
    /// and the remaining `RelayPlaintextCodec.maximumBytes` frame budget so
    /// accumulated unread completions can never block core session-state sync.
    public func fittingUnreadCompletedWorkflows(
        _ alerts: [AgentWorkflowCompletedAlert],
        watermark: UInt64? = nil,
        maximumFrameBytes: Int = RelayPlaintextCodec.maximumBytes,
        maximumAlertBytes: Int = AgentWorkflowCompletedAlert.maximumSnapshotBytes,
        maximumAlertCount: Int = AgentWorkflowCompletedAlert.maximumSnapshotItems
    ) -> SessionStateMessage {
        let normalized = alerts.normalizedCompletedWorkflowAlerts()
        guard !normalized.isEmpty else {
            return copy(
                pairId: pairId,
                unreadCompletedWorkflows: nil,
                unreadCompletedWorkflowCount: nil,
                unreadCompletedWorkflowWatermark: nil
            )
        }
        let effectiveWatermark = watermark ?? unreadCompletedWorkflowWatermark
        let effectiveFrameLimit = maximumFrameBytes - AgentWorkflowCompletedAlert.frameHeadroomMarginBytes
        let (bounded, totalCount) = AgentWorkflowCompletedAlert.boundedForSnapshot(
            normalized,
            maxBytes: maximumAlertBytes,
            maxCount: maximumAlertCount
        )
        let initial = copy(
            pairId: pairId,
            unreadCompletedWorkflows: bounded.isEmpty ? nil : bounded,
            unreadCompletedWorkflowCount: totalCount > bounded.count ? totalCount : nil,
            unreadCompletedWorkflowWatermark: effectiveWatermark
        )
        if
            let initialSize = try? RelayPayloadLimits.encodeFrame(.sessionState(initial)).count,
            initialSize <= effectiveFrameLimit {
            return initial
        }
        let base = copy(
            pairId: pairId,
            unreadCompletedWorkflows: nil,
            unreadCompletedWorkflowCount: totalCount,
            unreadCompletedWorkflowWatermark: effectiveWatermark
        )
        guard
            let baseSize = try? RelayPayloadLimits.encodeFrame(.sessionState(base)).count,
            baseSize <= effectiveFrameLimit else {
            return copy(
                pairId: pairId,
                unreadCompletedWorkflows: nil,
                unreadCompletedWorkflowCount: nil,
                unreadCompletedWorkflowWatermark: nil
            )
        }
        let fieldOverhead = 32
        let remaining = max(0, effectiveFrameLimit - baseSize - fieldOverhead)
        var (kept, _) = AgentWorkflowCompletedAlert.boundedForSnapshot(
            normalized,
            maxBytes: min(maximumAlertBytes, remaining),
            maxCount: maximumAlertCount
        )
        while !kept.isEmpty {
            let candidate = copy(
                pairId: pairId,
                unreadCompletedWorkflows: kept,
                unreadCompletedWorkflowCount: totalCount > kept.count ? totalCount : nil,
                unreadCompletedWorkflowWatermark: effectiveWatermark
            )
            if
                let size = try? RelayPayloadLimits.encodeFrame(.sessionState(candidate)).count,
                size <= effectiveFrameLimit {
                return candidate
            }
            kept.removeLast()
        }
        return base
    }

    /// Trims `unreadCompletedWorkflows` so a single-frame legacy encrypted
    /// `.sessionState` WebSocket message fits within `maximumEncryptedFrameBytes`.
    /// Preserves any existing higher `unreadCompletedWorkflowCount` and watermark
    /// when dropping details.
    public func fittingUnreadCompletedWorkflowsForLegacyFrame(
        senderKeyID: String,
        maximumEncryptedFrameBytes: Int = RelayPayloadLimits.maxWebSocketFrameBytes
    ) -> SessionStateMessage {
        let currentAlerts = (unreadCompletedWorkflows ?? []).normalizedCompletedWorkflowAlerts()
        let totalCount = max(currentAlerts.count, max(0, unreadCompletedWorkflowCount ?? 0))
        guard totalCount > 0 else {
            guard unreadCompletedWorkflowWatermark != nil else { return self }
            return copy(
                pairId: pairId,
                unreadCompletedWorkflows: nil,
                unreadCompletedWorkflowCount: nil,
                unreadCompletedWorkflowWatermark: nil
            )
        }
        if
            let currentSize = try? RelayPayloadLimits.encryptedFrameBytes(.sessionState(self), senderKeyID: senderKeyID),
            currentSize <= maximumEncryptedFrameBytes {
            return self
        }
        let countOnly = copy(
            pairId: pairId,
            unreadCompletedWorkflows: nil,
            unreadCompletedWorkflowCount: totalCount,
            unreadCompletedWorkflowWatermark: unreadCompletedWorkflowWatermark
        )
        guard
            let countOnlySize = try? RelayPayloadLimits.encryptedFrameBytes(.sessionState(countOnly), senderKeyID: senderKeyID),
            countOnlySize <= maximumEncryptedFrameBytes else {
            return copy(
                pairId: pairId,
                unreadCompletedWorkflows: nil,
                unreadCompletedWorkflowCount: nil,
                unreadCompletedWorkflowWatermark: nil
            )
        }
        guard !currentAlerts.isEmpty else { return countOnly }
        var low = 0
        var high = currentAlerts.count
        var best = countOnly
        while low < high {
            let mid = (low + high + 1) / 2
            let kept = Array(currentAlerts.prefix(mid))
            let candidate = copy(
                pairId: pairId,
                unreadCompletedWorkflows: kept,
                unreadCompletedWorkflowCount: totalCount > kept.count ? totalCount : nil,
                unreadCompletedWorkflowWatermark: unreadCompletedWorkflowWatermark
            )
            if
                let size = try? RelayPayloadLimits.encryptedFrameBytes(.sessionState(candidate), senderKeyID: senderKeyID),
                size <= maximumEncryptedFrameBytes {
                best = candidate
                low = mid
            } else {
                high = mid - 1
            }
        }
        return best
    }

    private func copy(
        pairId: String,
        unreadCompletedWorkflows: [AgentWorkflowCompletedAlert]?,
        unreadCompletedWorkflowCount: Int?,
        unreadCompletedWorkflowWatermark: UInt64?
    ) -> SessionStateMessage {
        SessionStateMessage(
            pairId: pairId,
            paneStates: paneStates,
            agentProjects: agentProjects,
            homeDirectory: homeDirectory,
            usageOverview: usageOverview,
            sidebarSortMode: sidebarSortMode,
            sharedTerminalLayouts: sharedTerminalLayouts,
            worktreeRepositories: worktreeRepositories,
            supportsDirectoryBrowsing: supportsDirectoryBrowsing,
            supportsDirectoryCreation: supportsDirectoryCreation,
            supportsSessionWorktrees: supportsSessionWorktrees,
            supportsSessionPinning: supportsSessionPinning,
            supportsAgentWindowLaunch: supportsAgentWindowLaunch,
            supportsAgentFork: supportsAgentFork,
            supportsAgentForkInheritance: supportsAgentForkInheritance,
            supportsAgentHandoff: supportsAgentHandoff,
            supportsSameAgentContextFork: supportsSameAgentContextFork,
            supportsAgentForkModelCustomization: supportsAgentForkModelCustomization,
            agentForkModelCustomizationPluginIDs: agentForkModelCustomizationPluginIDs,
            supportsAgentRestart: supportsAgentRestart,
            supportsAgentLogout: supportsAgentLogout,
            supportsAgentForkDirectory: supportsAgentForkDirectory,
            supportsTerminalPaste: supportsTerminalPaste,
            supportsCodexQuestionAcknowledgement: supportsCodexQuestionAcknowledgement,
            supportsTerminalFit: supportsTerminalFit,
            supportsPaneSplitSizing: supportsPaneSplitSizing,
            supportsFileBrowsing: supportsFileBrowsing,
            supportsFileDownloads: supportsFileDownloads,
            fileDownloadChunkBytes: fileDownloadChunkBytes,
            fileRequestConcurrencyLimit: fileRequestConcurrencyLimit,
            supportsFileUploads: supportsFileUploads,
            supportsMarkdownEditing: supportsMarkdownEditing,
            supportsRepositoryFileLinks: supportsRepositoryFileLinks,
            supportsWorkspaceClipboard: supportsWorkspaceClipboard,
            supportsBrowserAudio: supportsBrowserAudio,
            supportsBrowserSharing: supportsBrowserSharing,
            supportsBrowserBookmarks: supportsBrowserBookmarks,
            supportsBrowserExtensions: supportsBrowserExtensions,
            supportsPaneBrowser: supportsPaneBrowser,
            supportsBrowserStalePointerCleanup: supportsBrowserStalePointerCleanup,
            supportsAgentImageInput: supportsAgentImageInput,
            browserTabs: legacyBrowserTabs,
            supportsSimulatorViewing: supportsSimulatorViewing,
            supportsPaneSimulator: supportsPaneSimulator,
            supportsPaneSimulatorCreation: supportsPaneSimulatorCreation,
            supportsSimulatorClosing: supportsSimulatorClosing,
            supportsAgentHookTrust: supportsAgentHookTrust,
            supportsAgentModelControls: supportsAgentModelControls,
            agentControlProtocolVersion: agentControlProtocolVersion,
            agentModelShortcuts: agentModelShortcuts,
            supportsDashboard: supportsDashboard,
            agentWorkflowVersion: agentWorkflowVersion,
            agentScheduleVersion: agentScheduleVersion,
            orbieChatVersion: orbieChatVersion,
            agentChatVersion: agentChatVersion,
            orbieChatTargets: orbieChatTargets,
            workflowAgentPluginIDs: workflowAgentPluginIDs,
            simulatorTabs: legacySimulatorTabs,
            supportsPaneFiles: supportsPaneFiles, fileTabs: legacyFileTabs,
            workspaceIdentity: workspaceIdentity,
            hasAuthoritativePaneSnapshot: hasAuthoritativePaneSnapshot,
            supportsWorkspaceInputIdentity: supportsWorkspaceInputIdentity,
            supportsTerminalStreamIdentity: supportsTerminalStreamIdentity,
            supportsGuardedTerminalTabClose: supportsGuardedTerminalTabClose,
            supportsConditionalMarkHandled: supportsConditionalMarkHandled,
            supportsCtrlXAppUpdate: supportsCtrlXAppUpdate,
            supportsCtrlXAppUpdateCheck: supportsCtrlXAppUpdateCheck,
            ctrlXAppUpdate: ctrlXAppUpdate,
            independentResources: independentResources,
            supportsResourceAuthorization: supportsResourceAuthorization,
            supportsResourceRoomAttribution: supportsResourceRoomAttribution,
            agentTabMoves: agentTabMoves,
            sessionTabLayouts: sessionTabLayouts,
            roomNotesRevision: roomNotesRevision,
            supportsRoomNoteImages: supportsRoomNoteImages,
            supportsRoomNoteCompletion: supportsRoomNoteCompletion,
            supportsRoomNoteStatus: supportsRoomNoteStatus,
            supportsRoomNoteDates: supportsRoomNoteDates,
            supportsRoomNotePinning: supportsRoomNotePinning,
            supportsRoomNoteSync: supportsRoomNoteSync,
            supportsRoomNoteCatalog: supportsRoomNoteCatalog,
            supportsRemotePaneCapture: supportsRemotePaneCapture,
            supportsRemoteSessionSelect: supportsRemoteSessionSelect,
            supportsSessionCreateIfMissing: supportsSessionCreateIfMissing,
            supportsExtendedRemoteLaunch: supportsExtendedRemoteLaunch,
            supportsRepositoryFileQuery: supportsRepositoryFileQuery,
            supportsFileTabInitialDirectory: supportsFileTabInitialDirectory,
            supportsWorkflowStartAttachmentMerge: supportsWorkflowStartAttachmentMerge,
            supportsWorkflowStartNotify: supportsWorkflowStartNotify,
            supportsAcknowledgeCompletedWorkflows: supportsAcknowledgeCompletedWorkflows,
            supportsWorkflowDirectoryGuard: supportsWorkflowDirectoryGuard,
            unreadCompletedWorkflows: unreadCompletedWorkflows,
            unreadCompletedWorkflowCount: unreadCompletedWorkflowCount,
            unreadCompletedWorkflowWatermark: unreadCompletedWorkflowWatermark,
            supportsArchivedAgents: supportsArchivedAgents,
            archivedAgentsRevision: archivedAgentsRevision,
            supportsWorkspaceRooms: supportsWorkspaceRooms,
            workspaceRoomsRevision: workspaceRoomsRevision,
            roomWorkflowProtocolVersion: roomWorkflowProtocolVersion,
            supportsRemoteWorkflowModels: supportsRemoteWorkflowModels,
            supportsWorkflowEnhancements: supportsWorkflowEnhancements,
            supportsWorkflowAcceptance: supportsWorkflowAcceptance,
            supportsRequiredStartRoomID: supportsRequiredStartRoomID,
            supportsPresetMaxRounds: supportsPresetMaxRounds
        )
    }
}

/// Canonical terminal-window arrangement for one tmux session.
///
/// The Host assigns `revision`. Clients use tmux's process-stable window IDs
/// (`@1`, `@2`, ...) so window reordering does not invalidate the layout.
public struct SharedTerminalLayout: Codable, Sendable, Equatable {
    public let leftWindowId: String
    public let rightWindowIds: [String]
    public let selectedRightWindowId: String?
    public let splitRatio: Double
    public let revision: UInt64
    /// Session membership, including links whose panes are routed through another session.
    public let sessionWindowIds: [String]?

    public init(
        leftWindowId: String,
        rightWindowIds: [String] = [],
        selectedRightWindowId: String? = nil,
        splitRatio: Double = 0.5,
        revision: UInt64,
        sessionWindowIds: [String]? = nil
    ) {
        self.leftWindowId = leftWindowId
        self.rightWindowIds = rightWindowIds
        self.selectedRightWindowId = selectedRightWindowId
        self.splitRatio = splitRatio
        self.revision = revision
        self.sessionWindowIds = sessionWindowIds
    }
}

// MARK: - Pane State

/// Unified per-pane state combining tmux metadata, Claude session info, and runtime flags.
/// Used both locally on macOS and over the wire for iOS viewer sync.
public struct PaneState: Codable, Sendable, Identifiable {
    // MARK: - Tmux Pane Identity & Metadata

    /// The tmux pane ID (e.g., "%0", "%5")
    public let paneId: String

    /// The full target string (e.g., "mysession:0.1")
    public var target: String

    /// The session name containing this pane
    public var sessionName: String

    /// The window index within the session
    public var windowIndex: Int

    /// tmux's process-lifetime-stable window id (for example `@3`). Unlike
    /// `windowIndex`, this does not change when windows are reordered.
    /// Optional for wire compatibility with older hosts.
    public var tmuxWindowId: String?
    public var workspaceIdentity: WorkspacePaneIdentity?
    public var workspaceRecovery: WorkspacePaneRecovery?
    /// Session-scoped Orbie ownership, independent of its display name.
    public var orbieHostID: UUID?

    /// The pane index within the window
    public var paneIndex: Int

    /// The command currently running in the pane
    public var command: String?

    /// The current working directory of the pane
    public var currentPath: String?

    /// Width of the pane in columns
    public var width: Int

    /// Height of the pane in rows
    public var height: Int

    /// Whether this pane is the active pane in its window
    public var isActive: Bool

    /// The tmux window layout string for this pane's window
    public var windowLayout: String

    /// The tmux window name for this pane's window
    public var windowName: String

    /// Whether this pane's window is the active window in its session
    public var isWindowActive: Bool

    // MARK: - Custom Description

    /// User-defined description for this window, shown prominently in the sidebar
    public var customDescription: String?

    // MARK: - Custom Color

    /// User-assigned color for this session, shown as a dot in the sidebar.
    /// Persisted via the tmux `@ctrlx-color` user option.
    public var customColor: RoomColor?

    // MARK: - Custom Emoji

    /// User-assigned emoji for this session, shown as a small icon in the
    /// sidebar. Free-form text so any platform-supported emoji works.
    /// Persisted via the tmux `@ctrlx-emoji` user option.
    public var customEmoji: String?

    /// Whether this session is pinned across Mac and iOS (`@ctrlx-pinned`).
    /// `nil` or `false` means unpinned; omitted when unpinned or from older Hosts.
    public var isPinned: Bool?

    /// Latest Host-side user interaction timestamp (1s precision) for this room.
    /// Updated only on real user actions (terminal input, chat/prompt responses,
    /// room selection/creation, resource mutations) — never by passive tmux output
    /// or App restarts. Drives cross-device Recent ordering alongside `lastAgentActivityAt`.
    public var lastUserInteractionAt: Date?

    /// Latest Host-side per-pane user interaction timestamp in Unix milliseconds,
    /// persisted by durable pane identity so rapid switches between Agents in the
    /// same Room or Folder preserve sub-second ordering across `.iso8601` JSON
    /// encoders and drive cross-device "most recently visited Agent" selection.
    /// Omitted by older Hosts.
    public var lastPaneInteractionAtMs: Int64?

    /// Convenience `Date` view over `lastPaneInteractionAtMs`.
    public var lastPaneInteractionAt: Date? {
        get { lastPaneInteractionAtMs.map { Date(timeIntervalSince1970: Double($0) / 1_000) } }
        set { lastPaneInteractionAtMs = newValue.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded()) } }
    }

    // MARK: - Terminal State

    /// Terminal title detected via OSC escape sequences
    public var terminalTitle: String?

    // MARK: - Git State

    /// The git branch name for this pane's current working directory, if it's a git repo
    public var gitBranch: String?

    /// Canonical Host worktree path, used only to join its repository snapshot.
    public var gitWorktreePath: String?

    // MARK: - Agent Session

    /// The coding-agent session running in this pane, if any
    public var agentSession: AgentSession?
    /// Verified live control target published by the Host from native bindings or
    /// verified session identity; cleared immediately on switch/unverified/exit.
    /// Independent of `claudeSessionID` (Fork / Recovery / OTLP).
    public var agentControlTarget: AgentSessionControlTarget?

    /// Verified live conversation ID published by the control plane, if any.
    /// Independent of `claudeSessionID` (which backs Fork/Resume and OTLP joins).
    public var verifiedControlConversationID: String? {
        agentControlTarget?.conversationID
    }

    /// Best-effort conversation identifier for UI state keys and menu guards:
    /// prefers the verified live control-plane conversation ID when present.
    public var effectiveControlConversationID: String? {
        agentControlTarget?.conversationID ?? claudeSessionID
    }

    /// Latest run for this stable pane, supplied by the Host alongside Agent state.
    public var workflow: AgentWorkflowPaneStatus?
    /// Active cross-Agent handoff delivery status for this pane, if any.
    public var handoff: AgentHandoffPaneStatus?

    /// Whether this pane is running an explicit-completion workflow step that stopped
    /// without completing and is waiting for the user's reply in its Agent tab.
    public var isAwaitingWorkflowStepReply: Bool {
        workflow?.status == .running && workflow?.awaitingStepCompletion == true
    }

    /// Whether this pane's running workflow step was escalated as stalled (no progress).
    public var isWorkflowStepStalled: Bool {
        workflow?.status == .running && workflow?.stalled == true
    }

    /// Whether this pane itself needs direct human action in its Agent tab
    /// (open question/approval form, async question, awaiting workflow step reply, or stalled step),
    /// rather than workflow-level run detail.
    public var needsDirectAgentAttention: Bool {
        (displayedState == .waiting && agentSession?.needsHumanResponse == true)
            || isAwaitingWorkflowStepReply
            || isWorkflowStepStalled
    }

    /// A real question/approval or awaiting workflow step reply opens the Agent tab directly;
    /// unread completion cannot hide run-level workflow attention.
    public var showsWorkflowAttention: Bool {
        workflow?.needsAttention == true && !needsDirectAgentAttention
    }

    /// Latest Host task-event time used for session ordering, persisted by pane
    /// identity. Terminal output and viewing do not change it. Optional for older Hosts.
    public var lastAgentActivityAt: Date?

    /// Latest Codex question hook identity. Its presence advertises support for
    /// identity-checked expansion; older Hosts omit it. Not a response form.
    public var codexQuestionID: String?

    // MARK: - Behavior Flags

    /// Whether yolo mode is enabled (auto-approve permissions)
    public var yoloMode: Bool

    // MARK: - CLI Session State Override

    /// Manual session-state override, set via the ctrlx CLI's `session
    /// set-state` command or the sidebar's "Set State" context menu (issue #695).
    /// Overrides the indicator shown in the sidebar until cleared, either
    /// explicitly or by a hook event that updates the underlying session.
    public var cliSessionState: CLIRoomState?

    // MARK: - Editor Session

    /// Active prompt editor session (Ctrl-G), if any
    public var editorSession: EditorSessionInfo?

    // MARK: - Progress

    /// Latest `OSC 9;4` or CLI progress for this pane, if any. This real value
    /// takes priority over the working-agent fallback derived by
    /// `Collection<PaneState>.effectiveProgress`. `nil` means this pane has no
    /// active terminal progress.
    public var progress: TerminalProgressState?

    // MARK: - OTEL Telemetry (issue #597)

    /// The durable/hook conversation session ID running in this pane (wire key
    /// `claudeSessionID` frozen for cross-version compatibility across all plugins).
    /// Used to join OTEL telemetry, Hook events, Fork/Resume, and Agent Chat.
    /// Set from `applyState` / recovery; reset on new session or process exit.
    /// Do not conflate with `agentControlTarget?.conversationID` (live control plane).
    public var claudeSessionID: String?

    /// The current permission mode reported by the OTEL
    /// `permission_mode_changed` event (e.g. "plan", "acceptEdits",
    /// "bypassPermissions"). `nil` until the first mode change is observed.
    public var permissionMode: String?

    /// What triggered the latest permission-mode change (e.g. "shift_tab",
    /// "command"), from the OTEL event's `trigger` attribute. Shown in the
    /// session detail view alongside the mode.
    public var permissionModeTrigger: String?

    /// Quantitative, content-free OTEL telemetry (tokens, cost, latency, model,
    /// per-turn samples) accumulated by the Mac-local OTLP receiver. `nil` until
    /// the first `api_request` is observed for this pane's session.
    public var telemetry: SessionTelemetry?

    // MARK: - Session Recap (issue #598)

    /// A retrospective summary stamped when the session's last turn finished
    /// (`doneWorking`). Drives the recap card in the session detail. Cleared when
    /// a new turn starts (`working`) or the session ends, so its presence means
    /// "the agent just finished and nothing new has started".
    public var recap: SessionRecap?

    // MARK: - Computed Properties

    public var id: String {
        paneId
    }

    /// Window identifier combining session name and window index (e.g., "mysession:0")
    public var windowId: String {
        "\(sessionName):\(windowIndex)"
    }

    /// Stable identity for UI state that must survive tmux renumbering.
    public var stableWindowId: String {
        guard let tmuxWindowId, !tmuxWindowId.isEmpty else { return windowId }
        return tmuxWindowId
    }

    /// The state bucket currently shown for this pane: the manual "Set State"
    /// override wins, else the agent-derived state — matching `RoomStatusBadge`
    /// and `RemoteRoom.displayedState`. `nil` when the pane shows the plain
    /// terminal glyph (no override, no agent session). The menu bar dropdown and
    /// its badge count treat `== .waiting` as the needs-attention/pending bucket,
    /// so a manual override is honored there too (issue #702).
    public var displayedState: CLIRoomState? {
        if cliSessionState == nil, agentSession?.hasPendingQuestions == true {
            return .waiting
        }
        return CLIRoomState.displayed(override: cliSessionState, agentState: agentSession?.state)
    }

    public init(
        paneId: String,
        target: String = "",
        sessionName: String = "",
        windowIndex: Int = 0,
        tmuxWindowId: String? = nil,
        paneIndex: Int = 0,
        command: String? = nil,
        currentPath: String? = nil,
        width: Int = 80,
        height: Int = 24,
        isActive: Bool = false,
        windowLayout: String = "",
        windowName: String = "",
        isWindowActive: Bool = false,
        customDescription: String? = nil,
        customColor: RoomColor? = nil,
        customEmoji: String? = nil,
        isPinned: Bool? = nil,
        lastUserInteractionAt: Date? = nil,
        lastPaneInteractionAt: Date? = nil,
        terminalTitle: String? = nil,
        gitBranch: String? = nil,
        gitWorktreePath: String? = nil,
        agentSession: AgentSession? = nil,
        agentControlTarget: AgentSessionControlTarget? = nil,
        lastAgentActivityAt: Date? = nil,
        codexQuestionID: String? = nil,
        yoloMode: Bool = false,
        cliSessionState: CLIRoomState? = nil,
        editorSession: EditorSessionInfo? = nil,
        progress: TerminalProgressState? = nil,
        claudeSessionID: String? = nil,
        permissionMode: String? = nil,
        permissionModeTrigger: String? = nil,
        telemetry: SessionTelemetry? = nil,
        recap: SessionRecap? = nil,
        workspaceIdentity: WorkspacePaneIdentity? = nil,
        workspaceRecovery: WorkspacePaneRecovery? = nil,
        orbieHostID: UUID? = nil,
        handoff: AgentHandoffPaneStatus? = nil
    ) {
        self.paneId = paneId
        self.target = target
        self.sessionName = sessionName
        self.windowIndex = windowIndex
        self.tmuxWindowId = tmuxWindowId
        self.workspaceIdentity = workspaceIdentity
        self.workspaceRecovery = workspaceRecovery
        self.orbieHostID = orbieHostID
        self.handoff = handoff
        self.paneIndex = paneIndex
        self.command = command
        self.currentPath = currentPath
        self.width = width
        self.height = height
        self.isActive = isActive
        self.windowLayout = windowLayout
        self.windowName = windowName
        self.isWindowActive = isWindowActive
        self.customDescription = customDescription
        self.customColor = customColor
        self.customEmoji = customEmoji
        self.isPinned = isPinned
        self.lastUserInteractionAt = lastUserInteractionAt
        self.lastPaneInteractionAtMs = lastPaneInteractionAt.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded()) }
        self.terminalTitle = terminalTitle
        self.gitBranch = gitBranch
        self.gitWorktreePath = gitWorktreePath
        self.agentSession = agentSession
        self.agentControlTarget = agentControlTarget
        self.lastAgentActivityAt = lastAgentActivityAt
        self.codexQuestionID = codexQuestionID
        self.yoloMode = yoloMode
        self.cliSessionState = cliSessionState
        self.editorSession = editorSession
        self.progress = progress
        self.claudeSessionID = claudeSessionID
        self.permissionMode = permissionMode
        self.permissionModeTrigger = permissionModeTrigger
        self.telemetry = telemetry
        self.recap = recap
    }
}

// MARK: - Editor Session

/// Information about an active prompt editor session for relay to viewers.
/// Included in PaneState when a Ctrl-G editor session is active.
public struct EditorSessionInfo: Codable, Sendable {
    /// Unique identifier for this editor session
    public let sessionId: UUID
    /// The content of the file being edited
    public let content: String

    public init(sessionId: UUID, content: String) {
        self.sessionId = sessionId
        self.content = content
    }
}

// MARK: - Push Notification Token

/// Message from viewer to register a push notification token
public struct RegisterPushTokenMessage: Codable, Sendable {
    /// The APNs device token as a hex string
    public let deviceToken: String

    public init(deviceToken: String) {
        self.deviceToken = deviceToken
    }
}

/// Server response to push token registration
public struct PushTokenRegisteredMessage: Codable, Sendable {
    public let success: Bool
    public let error: String?

    public init(success: Bool, error: String? = nil) {
        self.success = success
        self.error = error
    }
}

// MARK: - Viewer Connection Notifications

/// Message sent when a paired viewer connects, includes public key for E2EE session establishment
public struct ViewerConnectedMessage: Codable, Sendable {
    /// Base64-encoded public key of the connecting viewer
    public let publicKey: String

    /// Unique identifier for the public key
    public let publicKeyId: String

    /// Device name the partner is reporting (viewer name when sent to host,
    /// host name when sent to viewer). `nil` when the partner hasn't been seen
    /// before or when the relay is using the legacy notification path that
    /// doesn't carry a name. Lets either side update the stored device name
    /// without waiting for a full re-pair.
    public let deviceName: String?

    /// Stable for one Relay socket, including registration/presence refreshes.
    public let connectionID: UUID?

    public init(publicKey: String, publicKeyId: String, deviceName: String? = nil, connectionID: UUID? = nil) {
        self.publicKey = publicKey
        self.publicKeyId = publicKeyId
        self.deviceName = deviceName
        self.connectionID = connectionID
    }

    public func isSameConnection(as previous: Self?) -> Bool {
        guard let connectionID, let previous else { return false }
        return connectionID == previous.connectionID && publicKey == previous.publicKey && publicKeyId == previous.publicKeyId
    }
}

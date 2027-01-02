#if os(macOS)
    import AntigravityPluginCore
    import AppKit
    import ClaudeCodePluginCore
    import CodexPluginCore
    import CtrlxCore
    import CtrlxEncryption
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CtrlxVaultCore
    import CtrlxVaultProtocol
    import Dependencies
    import Foundation
    import Logging
    import os

    /// A pending selection set by the menu bar to be consumed by MainView.
    public enum PendingMenuBarSelection: Equatable {
        case agent(AgentID, pairID: String?)
        case local(paneId: String)
        case remote(hostId: String, hostName: String, paneId: String)
    }

    /// Coordinates app-level services and their interactions for the macOS app.
    ///
    /// This class centralizes all service initialization, event wiring, and state synchronization
    /// that was previously scattered in the App struct. The App entry point should create this
    /// coordinator and use its public properties for environment injection.
    @Observable
    @MainActor
    final public class AppCoordinator {
        // MARK: - Public Services (for environment injection)

        /// Set by menu bar clicks to tell MainView which session to select when the panes window opens.
        public var pendingMenuBarSelection: PendingMenuBarSelection?
        public var notificationNavigationIssue: String?

        /// App settings
        public let settings: AppSettings

        /// Host-owned desktop app update status and installer.
        package let ctrlXAppUpdateService = CtrlXAppUpdateService()

        /// Unified Workspace Rooms client store (Relay account or self-hosted Primary Host).
        /// Cache directory is configured from `ctrlxPaths.stateRoot` in `setupWorkspaceRooms()`
        /// so isolated E2E instances and unit tests never touch the live user's cache on `init`.
        public let workspaceRoomStore = WorkspaceRoomStore()

        /// Local Primary Host durable Workspace Rooms store (`<stateRoot>/rooms.json`).
        @ObservationIgnored package var hostWorkspaceRooms: HostWorkspaceRoomStore?

        public enum MainSidebarTab: String, Equatable, Hashable, Sendable {
            case rooms
            case workflows
        }

        public enum ActiveWorkspaceMode: Equatable, Hashable, Sendable {
            case directorySession
            case room(UUID)
        }

        public var mainSidebarTab: MainSidebarTab = .rooms
        public var activeWorkspaceMode: ActiveWorkspaceMode = .directorySession
        /// Incremented when an action requires the main window's sidebar to be expanded
        /// (e.g. `⌘⇧W`, notifications, `Open Run`, or `Show Rooms` while collapsed).
        public var revealMainSidebarRequest = 0
        @ObservationIgnored package var workbenchHooks = WorkbenchPresentationHooks()
        @ObservationIgnored package var workbenchPresentationStorage: AnyObject?
        /// Shared unconfirmed-start store across main window, standalone window, and Agent popovers.
        package let unconfirmedWorkflowStartStore = AgentWorkflowUnconfirmedStartStore()
        /// Navigation for the main window's embedded Workflows sidebar tab.
        package let workflowNavigation: AgentWorkflowNavigation
        /// Independent navigation for the standalone `Window("Workflows", id: "workflows")` scene.
        package let standaloneWorkflowNavigation: AgentWorkflowNavigation
        package let completedAttentionClear = CompletedAttentionClearController()
        @ObservationIgnored package var orbieModelCatalogCache: [String: OrbieModelCatalogCacheEntry] = [:]
        @ObservationIgnored package var orbieEngineReadinessCache: [String: OrbieEngineReadinessCacheEntry] = [:]
        @ObservationIgnored package lazy var orbiePanel = OrbiePanelController(settings: settings) { [weak self] in self?.orbie?.record?.enabled == true }
        package var showsOrbitersRequested = false
        package var remoteOrbieChat: OrbieChatNavigation?
        @ObservationIgnored package var openRemoteOrbieChatAction: (() -> Void)?

        /// Owns the hosted-relay license status and trial-expiry alerting
        /// (Task 14).
        public let licenseManager: LicenseManager

        /// Opens the Settings window from a non-view context (e.g. the
        /// trial-expiry notification tap handler). SwiftUI's `openSettings`
        /// environment action only exists inside a View, so this is captured
        /// once from a view that's guaranteed to run at launch and stored here.
        public var openSettingsAction: (() -> Void)?
        public var openWorkflowsAction: (() -> Void)?

        /// Switches the main window to the embedded Workflows tab, optionally routing
        /// to a Host, Configuration, or Run while honoring active Start draft guards.
        public func openMainWorkflows(
            path: [AgentWorkflowNavigation.Destination]? = nil,
            route: String? = nil,
            source: AgentWorkflowNavigation.PendingNavigationRequest.Source = .userSelection
        ) {
            prepareMainWorkflowsNavigation(path: path, route: route, source: source)
            NSApp?.setActivationPolicy(.regular)
            openWorkflowsAction?()
            if NSApp != nil {
                bringCtrlxAppToFront()
            }
        }

        package func prepareMainWorkflowsNavigation(
            path: [AgentWorkflowNavigation.Destination]? = nil,
            route: String? = nil,
            source: AgentWorkflowNavigation.PendingNavigationRequest.Source = .userSelection
        ) {
            if let path {
                workflowNavigation.requestNavigation(to: path, source: source)
            } else if let route {
                workflowNavigation.openHost(route: route, source: source)
            } else if workflowNavigation.path.isEmpty {
                workflowNavigation.openHost(route: "local", source: source)
            }
            mainSidebarTab = .workflows
            revealMainSidebarRequest &+= 1
        }

        /// Tmux interaction service
        public let tmuxService: TmuxService

        public let agentBrowser: AgentBrowserService
        public let agentSimulator = AgentSimulatorService()
        public let cliInstaller = CLIInstaller()
        package let hostDashboard = HostDashboardService()
        public let dashboardStore = DashboardStore()
        @ObservationIgnored package var vaultDirectoryWatcher: VaultDirectoryWatcher?
        @ObservationIgnored package var hasLegacyAntigravityGeminiKey = false
        /// Tracks Vault entries (`"<pluginID>.<providerID>"`) whose on-disk
        /// `providers.json` policy disagrees with Keychain's authoritative slot
        /// (`R05`). Non-nil presence prevents displaying stale `Vault · Touch ID`.
        @ObservationIgnored package var vaultPolicyMismatches: [String: VaultAccessPolicy?] = [:]
        /// Snapshot of the latest non-prompting `inspectPolicies` entries keyed
        /// by `"<pluginID>.<providerID>"` (`R05` / `R06` / `R09`). Captured at
        /// Settings load/refresh time so standalone Gemini policy switches
        /// preserve CAS while recovering `pending` dual-writes cleanly.
        @ObservationIgnored package var vaultPolicySyncEntries: [String: VaultPolicySyncEntry] = [:]
        @ObservationIgnored package let dashboardRefreshCoalescer = DashboardRefreshCoalescer()
        @ObservationIgnored package let managedAccountLoginGate = ManagedAccountLoginCleanupGate()

        public func dashboardEndpoints() -> [DashboardEndpoint] {
            dashboardEndpoints(forceRefresh: false)
        }

        package func dashboardEndpoints(forceRefresh: Bool) -> [DashboardEndpoint] {
            [DashboardEndpoint(
                host: DashboardHost(id: "local", name: "This Mac", isLocal: true, isConnected: true, isSupported: true),
                read: { try await self.dashboardSnapshot(forceRefresh: forceRefresh) }
            )] + settings.pairedHosts.map {
                .remote($0, manager: viewerConnectionManager, usage: remoteRoomStore?.usageOverview(for: $0.id))
            }
        }

        package let hostFileTabs = HostFileTabService()
        package let roomCreationGate = RoomCreationGate()
        package let resourceRooms = HostResourceRoomStore()
        package let sessionTabLayouts = HostRoomTabLayouts()
        package var workspaceRecovery: WorkspaceRecoveryController?
        package let recoveredWorkspaceDrafts = WorkspaceRecoveryDrafts()
        package var workspaceRecoveryReady = false
        package var workspaceAgentDiscoveryComplete = false
        @ObservationIgnored package var recoveryAgentDescriptors: [UUID: (source: AgentForkSource, runtimeID: String, descriptor: AgentResumeDescriptor)] = [:]
        @ObservationIgnored package var recoveryDescriptorRetryBackoff = RecoveryDescriptorRetryBackoff()
        @ObservationIgnored package var recoveryRoleListCache = RecoveryRoleListCache()
        @ObservationIgnored package var recoveryClockNow: @MainActor () -> ContinuousClock.Instant = { .now }

        /// Pane state and session tracking manager
        public let windowManager: MirrorWindowManager

        /// Connected viewer manager for multiple viewer connections
        public package(set) var connectedViewerManager: ConnectedViewerManager?

        /// Viewer connection manager for connecting to remote hosts (viewer mode)
        public package(set) var viewerConnectionManager: ViewerConnectionManager?

        /// Host A Relay v2 network egress gateway (off MainActor actor).
        public let hostEgressGateway = HostEgressGateway()

        /// Host B local fixed-port HTTP CONNECT / SOCKS5 proxy manager for Surge.
        public let localEgressProxyManager = LocalEgressProxyManager()

        /// Observable snapshot of the local Host Swift build queue for Settings UI.
        public let swiftBuildQueueMonitor: SwiftBuildQueueMonitor

        /// Local Host actor managing queued Swift compilations and bounded parallelism.
        public let swiftBuildQueue: SwiftBuildQueueService

        /// Session store for remote host sessions (viewer mode)
        public package(set) var remoteRoomStore: RoomStore?

        /// Error message if service setup failed (e.g., E2EE initialization)
        public private(set) var setupError: String?

        /// Terminal stream service for viewer live streaming
        public let terminalStreamService: TerminalStreamService

        /// Pane stream manager for sharing streams between UI and streaming
        public let paneStreamManager: PaneStreamManager

        /// Control client manager for tmux control mode connections
        public let controlClientManager: TmuxControlClientManager

        /// Device pairing manager
        public private(set) var pairingManager: PairingManager?

        /// E2EE service for encryption
        public private(set) var e2eeService: E2EEService?

        /// Stored key pair for E2EE
        public private(set) var keyPair: StoredKeyPair?

        /// Editor session manager for Ctrl-G prompt editing
        public let editorSessionManager: EditorSessionManager

        /// Persists in-progress edits for remote viewer editor overlays, keyed by session UUID.
        public let remoteEditorContentStore: RemoteEditorContentStore

        /// Holds "Claude wrote a markdown file — open it?" prompts per tmux session.
        public let markdownOpenSuggestionStore: MarkdownOpenSuggestionStore

        @ObservationIgnored
        @Dependency(AgentChatAttachmentStore.self) package var chatAttachmentStore

        // MARK: - Editor Override (issue #591)

        /// Result of this launch's `$VISUAL`-survival probe, or nil until it
        /// finishes. Read by the consent dialog and the Settings status line.
        public private(set) var editorOverrideProbeResult: VisualProbeResult?

        /// Drives the consent dialog sheet. Set true on the first session creation
        /// when the probe found a conflict and the mode is still `.ask`.
        public var isShowingEditorOverrideDialog = false

        /// Per-`(sourceKey, roomID)` key isolating concurrent promotion observations across
        /// multiple Primary Hosts targeting the same physical session (#11).
        package struct SameSourcePromotionKey: Hashable, Sendable {
            package let sourceKey: String
            package let roomID: UUID
        }

        /// Tracks same-source promotion pin landing/expiry state without deleting the durable pin
        /// from `AgentNotesStore` on arrival, distinguishing stale pre-delete Room snapshots from
        /// newly committed promotions (#11).
        package struct SameSourcePromotionObservation: Equatable, Sendable {
            package let sourceKey: String
            package var observedAt: Date
            package var requiredSnapshotEpoch: UInt64 = 0
            package var supersededCreatedAt: Date?
            package var supersededRoomRevision: Int?
            package var sawAbsentSincePin = false
            package var landed = false
        }

        package static let sameSourcePromotedNoteProtectionTTL: TimeInterval = 120
        @ObservationIgnored package var sameSourcePromotedNoteClock: @MainActor () -> Date = { Date() }
        @ObservationIgnored package var sameSourcePromotedNoteObservedAt: [SameSourcePromotionKey: SameSourcePromotionObservation] = [:]
        @ObservationIgnored package var verifiedAbsentSameSourceNoteRooms: [SameSourcePromotionKey: Date] = [:]
        @ObservationIgnored package var inFlightSameSourcePinVerifications: Set<SameSourcePromotionKey> = []

        /// Latches once the consent dialog has been offered this launch so it
        /// isn't re-presented on every subsequent session creation.
        @ObservationIgnored private var hasPresentedEditorOverrideDialogThisLaunch = false

        // MARK: - In-Process Plugin Runtime (additive; coexists with HookServerService)

        /// On-disk layout for the in-process plugin runtime. Built in
        /// `setupAllServices()` from `--ctrlx-state-root` (E2E isolation) or
        /// the default `~/.ctrlx` tree.
        ///
        /// `internal` (not `private`) so `@testable import` tests can inject a
        /// temp-dir `CtrlxPaths` without calling `setupAllServices()`.
        @ObservationIgnored package var ctrlxPaths: CtrlxPaths?

        /// Owns the plugin factory table + enabled-core lifecycle.
        ///
        /// `internal` (not `private`) so `@testable import` tests can inject a
        /// pre-configured `PluginRegistry` without calling `setupAllServices()`.
        @ObservationIgnored package var pluginRegistry: PluginRegistry? {
            didSet {
                let registry = pluginRegistry
                windowManager.nativeControlIdentityLookup = { [weak registry] pluginID, paneID, processID, runtimeID in
                    guard let provider = registry?.core(pluginID) as? any AgentNativeControlIdentityProviding else {
                        return nil
                    }
                    return provider.nativeControlIdentity(paneID: paneID, processID: processID, runtimeID: runtimeID)
                }
            }
        }

        @ObservationIgnored private var pendingPluginSettings: [String: Data?] = [:]
        @ObservationIgnored package var agentModelCatalogs: [String: AgentModelRuntimeCache] = [:]
        @ObservationIgnored package var agentModelCatalogCache = AgentModelCatalogCache()
        @ObservationIgnored package var agentHookTrustRequests: Set<String> = []
        @ObservationIgnored package var skippedCodexHookReviews: [String: String] = [:]
        @ObservationIgnored package var agentModelRequests: Set<String> = []
        @ObservationIgnored package let agentConfigWriteLock = AgentPaneConfigWriteLock()
        @ObservationIgnored package var windowRenameRevisions: [UUID: UInt64] = [:]
        @ObservationIgnored package var windowRenameTitles: [UUID: String] = [:]
        @ObservationIgnored package var agentTabAutoTitleCoordinator: AgentTabAutoTitleCoordinator?
        @ObservationIgnored package var openCodeControlRuntimeByPane: [String: String] = [:]
        @ObservationIgnored package var antigravityPresenceRootByPane: [String: (runtimeID: String, root: String)] = [:]
        @ObservationIgnored package var terminalInteractionProbeTasks: [TerminalInteractionProbeKey: Task<Void, Never>] = [:]
        @ObservationIgnored package var pendingTerminalInteractionProbes: [TerminalInteractionProbeKey: Date] = [:]
        @ObservationIgnored package let agentModelReads = AgentModelReadRequests()
        @ObservationIgnored package let agentModelDisplayCache = AgentModelDisplayCache()
        @ObservationIgnored package let agentModelSwitches = AgentModelSwitches()
        @ObservationIgnored package let localOrbieDrafts = ChatDrafts(namespace: "orbie.local.chat.draft.")
        package let agentModelPreferences: AgentModelPreferences
        package let agentNotes = AgentNotesStore(loadsAsynchronously: true)
        package let archivedAgents = ArchivedAgentStore()
        @ObservationIgnored package let archivedAgentTracker = ArchivedAgentCaptureTracker()
        @ObservationIgnored package var archivedAgentCaptureKeys: Set<String> = []
        @ObservationIgnored package var needsAuthoritativeArchiveReconciliation = false
        @ObservationIgnored package var deferredNaturalExitPaneIDs: Set<UUID> = []
        @ObservationIgnored package lazy var archivedAgentLauncher: ArchivedAgentLaunchService = makeArchivedAgentLauncher()
        @ObservationIgnored private lazy var notesCLI = RoomNotesCLIService(store: agentNotes, rooms: { [weak self] in self?.resourceRooms.availableSessions ?? [] }, roomForPane: { [weak self] pane in self?.windowManager.paneStates[pane]?.workspaceIdentity?.sessionID })
        @ObservationIgnored private lazy var agentCLI = AgentCLIService(
            instances: { [weak self] in
                guard let catalog = await self?.agentRuntimeCatalog else { throw AgentForkError("The Agent directory is still starting.") }
                return try await catalog.snapshot(refresh: true)
            },
            source: { [weak self] instance in
                guard let self else { throw AgentForkError("Host is shutting down.") }
                return try await self.cliAgentSource(instance)
            },
            prepare: { [weak self] source in
                guard let self else { throw AgentForkError("Host is shutting down.") }
                return try await self.prepareAgentFork(source, expectedWorkspacePane: source.workspaceIdentity)
            },
            sourceProviderID: { [weak self] source in
                guard let self else { throw AgentForkError("Host is shutting down.") }
                return try await self.agentForkSourceInvocation(source).providerID
            },
            fork: { [weak self] request in
                guard let self else { throw AgentForkError("Host is shutting down.") }
                return try await self.forkAgentSession(request, expectedWorkspacePane: request.source.workspaceIdentity)
            },
            message: { [weak self] id in try await self?.agentMessages?.store.message(id) }
        )

        private func cliAgentSource(_ instance: AgentWorkflowInstance) async throws -> AgentForkSource {
            guard let pane = windowManager.paneStates[instance.paneID], let source = AgentForkSource(pane: pane) else { throw AgentForkError("The current native conversation is not verified.") }
            let identity = try await captureAgentForkIdentity(source, runtimeID: instance.processRuntimeID)
            guard
                identity.processID == String(instance.processID), identity.source.sessionID == instance.conversationID,
                identity.source.workspaceIdentity?.isSamePane(as: instance.workspacePane) == true else { throw AgentForkError("The Agent process or conversation changed.") }
            return identity.source
        }

        @ObservationIgnored private let utilityCLI = HostUtilityCLIService()

        @ObservationIgnored package var agentRuntimeCatalog: AgentRuntimeCatalog?
        @ObservationIgnored package var agentRoleRecovery: AgentRoleRecovery?
        @ObservationIgnored package var roleResumeTitleSyncTasks: [UUID: Task<Void, Never>] = [:]
        @ObservationIgnored package var roleResumeTitleSyncRetryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(3)]
        @ObservationIgnored package var orbieSessionPlacement: OrbieSessionPlacement?
        @ObservationIgnored package var agentMessages: AgentMessageService?
        @ObservationIgnored package var agentMessageAutoResume: AgentMessageAutoResume?
        @ObservationIgnored package var agentMessageAutoRetry: AgentMessageAutoRetry?
        @ObservationIgnored package let agentChatReadChecks = AgentChatReadChecks()
        @ObservationIgnored package var agentChatHistory = AgentChatHistory()
        @ObservationIgnored package var agentChatIndex: AgentChatIndex?
        @ObservationIgnored package var agentWorkflowNotifications: AgentWorkflowNotificationDelivery?
        @ObservationIgnored package var agentWorkflowInputGate: AgentWorkflowInputGate?
        @ObservationIgnored package var agentWorkflowStore: AgentWorkflowStore?
        @ObservationIgnored package var agentWorkflowDelegatedStore: AgentWorkflowDelegatedStore?
        @ObservationIgnored package var agentWorkflowDelegatedRuntime: AgentWorkflowDelegatedRuntime?
        @ObservationIgnored package var agentWorkflowPresentationTask: Task<Void, Never>?
        @ObservationIgnored package var agentScheduleStore: AgentScheduleStore?
        package var agentScheduleService: AgentScheduleService?
        @ObservationIgnored package var agentScheduleMessageObserverTask: Task<Void, Never>?
        @ObservationIgnored package var agentScheduleWakeObserverTask: Task<Void, Never>?

        package var agentWorkflowService: AgentWorkflowService?

        package var agentWorkflowStartupError: String?
        package var orbieSessionPlacementIssue: String?

        package var orbie: OrbieService?
        package var feishu: FeishuService?
        package var orbiters: OrbiterService?
        @ObservationIgnored package var orbiterScheduleTask: Task<Void, Never>?
        @ObservationIgnored package var orbieDelegationTask: Task<Void, Never>?
        @ObservationIgnored package var orbieQueries: OrbieQueryService?

        @ObservationIgnored package var agentWorkflowAgentService: AgentWorkflowAgentService?

        @ObservationIgnored package var agentWorkflowRunner: AgentWorkflowRunner?

        @ObservationIgnored package var agentWorkflowEvents: AgentWorkflowEventRouter?

        @ObservationIgnored package var agentWorkflowCompletion: AgentWorkflowCompletionMonitor?

        @ObservationIgnored package var agentHandoffService: AgentHandoffService?
        @ObservationIgnored package var agentHandoffPresentationTask: Task<Void, Never>?
        @ObservationIgnored package var agentHandoffMessageObserverTask: Task<Void, Never>?

        package struct ForkCreationReceipt: Sendable, Equatable {
            package let paneID: String
            package let sessionName: String
            package let serverID: String?
            package let routedToDirectorySession: Bool
        }

        @ObservationIgnored private var recentForkReceipts: [String: ForkCreationReceipt] = [:]

        package func recordForkCreationReceipt(_ receipt: ForkCreationReceipt) {
            if recentForkReceipts.count >= 64 {
                recentForkReceipts.removeAll(keepingCapacity: true)
            }
            recentForkReceipts[receipt.paneID] = receipt
        }

        @ObservationIgnored package lazy var agentForkService = makeAgentForkService()
        @ObservationIgnored package lazy var agentRestartService = makeAgentRestartService(manualFolderTrust: true)
        @ObservationIgnored package var agentPromptMonitor: AgentPromptMonitor?

        private func makeAgentForkService() -> AgentForkService {
            AgentForkService(
                source: { [weak self] paneID in self?.windowManager.paneStates[paneID].flatMap(AgentForkSource.init(pane:)) },
                core: { [weak self] pluginID in self?.pluginRegistry?.core(pluginID) as? any AgentSessionForking },
                refresh: { [weak self] in
                    guard let self else { return }
                    windowManager.updatePaneStates(from: await tmuxService.refreshPanes())
                    await refreshAgentCommandIdentity()
                },
                refreshScan: { [weak self] in
                    guard let self else { return nil }
                    windowManager.updatePaneStates(from: await tmuxService.refreshPanes())
                    return await refreshAgentCommandIdentity()
                },
                inherit: { [weak self] source, projectPath in
                    guard let self else { throw AgentForkError("Host is shutting down.") }
                    return try await inheritedAgentForkLaunch(source, projectPath: projectPath)
                },
                inheritWithOptions: { [weak self] source, projectPath, scanMode in
                    guard let self else { throw AgentForkError("Host is shutting down.") }
                    return try await inheritedAgentForkLaunch(source, projectPath: projectPath, scanMode: scanMode)
                },
                sourceSettings: { [weak self] source in
                    guard let self else { throw AgentForkError("Host is shutting down.") }
                    return try await prepareAgentForkSourceSettings(source)
                },
                sourceContextWithScan: { [weak self] source, scanMode in
                    guard let self else { throw AgentForkError("Host is shutting down.") }
                    return try await prepareAgentForkSourceContext(source, scanMode: scanMode)
                },
                sourceContextWithOptions: { [weak self] source, scanMode, awaitModelCatalog in
                    guard let self else { throw AgentForkError("Host is shutting down.") }
                    return try await prepareAgentForkSourceContext(
                        source,
                        scanMode: scanMode,
                        awaitModelCatalog: awaitModelCatalog
                    )
                },
                sourceInvocation: { [weak self] source in
                    guard let self else { throw AgentForkError("Host is shutting down.") }
                    return try await agentForkSourceInvocation(source)
                },
                sourceInvocationWithOptions: { [weak self] source, scanMode, includeLiveModels in
                    guard let self else { throw AgentForkError("Host is shutting down.") }
                    return try await agentForkSourceInvocation(
                        source,
                        scanMode: scanMode,
                        includeLiveModels: includeLiveModels
                    )
                },
                providerOptions: { [weak self] pluginID in
                    guard let self else { return [] }
                    let enriched = agentProviderPresentation(id: pluginID).options
                    if !enriched.isEmpty {
                        return enriched
                    }
                    if let selecting = pluginRegistry?.core(pluginID) as? any AgentProviderSelecting {
                        return await selecting.providerOptions()
                    }
                    return []
                },
                providerModelOptions: { [weak self] pluginID in
                    guard let self, let core = pluginRegistry?.core(pluginID) else { return [:] }
                    let options = agentProviderPresentation(id: pluginID).options
                    var catalog: [String: [AgentModelOption]] = [:]
                    if let codex = core as? CodexPluginCore {
                        for option in options where option.kind == .customAPI {
                            if let models = await codex.customProviderModelOptions(providerID: option.id), !models.isEmpty {
                                catalog[option.id] = models
                            }
                        }
                    } else if let claude = core as? ClaudeCodePluginCore {
                        for option in options where option.kind == .customAPI {
                            if let models = await claude.customProviderModelOptions(providerID: option.id), !models.isEmpty {
                                catalog[option.id] = models
                            }
                        }
                    } else if let agy = core as? AntigravityPluginCore {
                        for option in options where option.kind == .customAPI {
                            if let models = await agy.customProviderModelOptions(providerID: option.id), !models.isEmpty {
                                catalog[option.id] = models
                            }
                        }
                    }
                    return catalog
                },
                launch: { [weak self] source, windowName, prepared, providerID, creationID, inheritsSource in
                    guard let self else { throw OrbieSessionPlacement.NotStarted(reason: "Host is shutting down.") }
                    return try await launchForkedAgentTab(
                        source: source,
                        windowName: windowName,
                        titleOrigin: creationID != nil ? .explicitManual : .automaticFollowing,
                        prepared: prepared,
                        providerID: providerID,
                        creationID: creationID,
                        inheritsSource: inheritsSource
                    )
                },
                launchWithTitleOrigin: { [weak self] source, windowName, titleOrigin, prepared, providerID, creationID, inheritsSource in
                    guard let self else { throw OrbieSessionPlacement.NotStarted(reason: "Host is shutting down.") }
                    return try await launchForkedAgentTab(
                        source: source,
                        windowName: windowName,
                        titleOrigin: titleOrigin,
                        prepared: prepared,
                        providerID: providerID,
                        creationID: creationID,
                        inheritsSource: inheritsSource
                    )
                },
                launchForWorkflow: { [weak self] source, windowName, titleOrigin, prepared, options, inheritsSource in
                    guard let self else { throw AgentWorkflowError("Host is shutting down.") }
                    return try await launchWorkflowForkedAgentTab(
                        source: source,
                        windowName: windowName,
                        titleOrigin: titleOrigin,
                        prepared: prepared,
                        options: options,
                        inheritsSource: inheritsSource
                    )
                },
                prepareHandoff: { [weak self] source, expectedWorkspacePane in
                    await self?.agentHandoffService?.prepare(source, expectedWorkspacePane: expectedWorkspacePane)
                },
                prepareHandoffWithOptions: { [weak self] source, expectedWorkspacePane, includePreview in
                    await self?.agentHandoffService?.prepare(
                        source,
                        expectedWorkspacePane: expectedWorkspacePane,
                        includePreview: includePreview
                    )
                },
                executeHandoff: { [weak self] request, expectedWorkspacePane in
                    guard let self else { throw AgentForkError("Host is shutting down.") }
                    guard let service = self.agentHandoffService else {
                        throw AgentForkError("Cross-Agent handoff is unavailable on this Host.")
                    }
                    return try await service.execute(request, expectedWorkspacePane: expectedWorkspacePane)
                }
            )
        }

        private func launchForkedAgentTab(
            source: AgentForkSource,
            windowName: String,
            titleOrigin: TmuxWindowTitleOrigin,
            prepared: RoomLaunchPreparation,
            providerID: String?,
            creationID: UUID?,
            inheritsSource: Bool
        ) async throws -> String {
            if let creationID {
                try await validateOrbiterFork(creationID, source: source)
            }
            let sourcePreferences = source.workspaceIdentity.map {
                agentModelPreferences.preferences(for: .init(hostID: "local", windowID: $0.windowID))
            }
            let shortcutDefaults = inheritsSource
                ? sourcePreferences?.defaults ?? sourcePreferences?.hidden ?? .init()
                : forkAgentModelShortcuts(pluginID: source.pluginID, providerID: providerID)
            let vaultLaunch: TmuxService.PreparedVaultLaunch
            do {
                vaultLaunch = try await tmuxService.prepareVaultLaunch(prepared)
            } catch where creationID != nil {
                throw OrbieSessionPlacement.NotStarted(reason: error.localizedDescription)
            }
            let agentLaunch = vaultLaunch.agentLaunch
            let forkPromptLaunch = Self.forkPromptLaunch(
                pluginID: source.pluginID,
                preparation: vaultLaunch.preparation,
                agentLaunchPresent: agentLaunch != nil
            )
            let paneID: String
            var createdSessionName = source.sessionName
            var createdServerID: String? = source.workspaceIdentity?.serverID
            var routedToDirectorySession = false
            do {
                if let creationID {
                    guard let placement = orbieSessionPlacement else { throw OrbieSessionPlacement.NotStarted(reason: "The Orbie room is unavailable.") }
                    let identity = try await placement.launch(anchor: orbieSessionAnchor) { [self] session in
                        try await validateOrbiterFork(creationID, source: source)
                        let created: String
                        let serverID: String
                        if let session {
                            created = try await tmuxService.newWindow(
                                sessionName: session.name, workingDirectory: prepared.workingDirectory,
                                windowName: windowName, titleOrigin: .explicitManual,
                                runCommand: agentLaunch?.command, launchPayload: agentLaunch?.payload,
                                forceLoginShell: true, expectedWorkspacePane: session.identity,
                                expectedSourcePaneID: source.paneID, expectedSourceIdentity: source.workspaceIdentity, creationID: creationID,
                                promptLaunch: forkPromptLaunch
                            )
                            serverID = session.identity.serverID
                            createdSessionName = session.name
                        } else {
                            let new = try await tmuxService.createSession(
                                baseName: "Orbie", width: 120, height: 40, workingDirectory: prepared.workingDirectory,
                                runCommand: agentLaunch?.command, launchPayload: agentLaunch?.payload,
                                firstWindowName: windowName, firstWindowTitleOrigin: .explicitManual,
                                creationID: creationID, sessionOptions: placement.sessionOptions,
                                expectedSourcePaneID: source.paneID, expectedSourceIdentity: source.workspaceIdentity,
                                promptLaunch: forkPromptLaunch
                            )
                            created = new.paneId
                            serverID = new.serverID
                            createdSessionName = new.sessionName
                        }
                        createdServerID = serverID.isEmpty ? createdServerID : serverID
                        routedToDirectorySession = createdSessionName != source.sessionName
                        return .init(paneID: created, scope: .init(hostID: placement.hostID, serverID: serverID), pluginID: source.pluginID)
                    }
                    try await vaultLaunch.awaitReady()
                    await refreshOrbiterForkPlacement(.init(hostID: placement.hostID, paneID: identity.paneID), creationID: creationID)
                    guard let current = tmuxService.panes.first(where: { $0.workspaceIdentity?.isSamePane(as: identity) == true }) else {
                        throw AgentForkError("The Fork tab may have started. Refresh before retrying.")
                    }
                    paneID = current.paneId
                    createdSessionName = current.sessionName
                    createdServerID = current.workspaceIdentity?.serverID ?? createdServerID
                    routedToDirectorySession = createdSessionName != source.sessionName
                } else {
                    if
                        let resolvedDir = prepared.workingDirectory,
                        TmuxWindowCreation.routesToDistinctDirectory(
                            sessionName: source.sessionName,
                            workingDirectory: resolvedDir,
                            resourceSessionID: nil,
                            tmux: tmuxService
                        ) {
                        let created = try await tmuxService.createOrReuseDirectoryPane(
                            workingDirectory: resolvedDir,
                            preferredBaseName: nil,
                            width: 120,
                            height: 40,
                            runCommand: agentLaunch?.command,
                            launchPayload: agentLaunch?.payload,
                            firstWindowName: windowName,
                            firstWindowTitleOrigin: titleOrigin,
                            creationID: creationID,
                            expectedSourcePaneID: source.paneID,
                            expectedSourceIdentity: source.workspaceIdentity,
                            promptLaunch: forkPromptLaunch
                        )
                        paneID = created.paneId
                        createdSessionName = created.sessionName
                        createdServerID = created.serverID.isEmpty ? createdServerID : created.serverID
                        routedToDirectorySession = true
                    } else {
                        paneID = try await tmuxService.newWindow(
                            sessionName: source.sessionName, workingDirectory: prepared.workingDirectory,
                            windowName: windowName, titleOrigin: titleOrigin,
                            runCommand: agentLaunch?.command, launchPayload: agentLaunch?.payload,
                            forceLoginShell: true, expectedWorkspacePane: source.workspaceIdentity, expectedSourcePaneID: source.paneID,
                            creationID: creationID,
                            promptLaunch: forkPromptLaunch
                        )
                    }
                    try await vaultLaunch.awaitReady()
                }
            } catch {
                vaultLaunch.cleanup()
                throw error
            }
            recordForkCreationReceipt(ForkCreationReceipt(
                paneID: paneID,
                sessionName: createdSessionName,
                serverID: createdServerID,
                routedToDirectorySession: routedToDirectorySession
            ))
            // `tmuxService.newWindow` already refreshed panes; reuse that snapshot
            // immediately if the new pane is already visible, avoiding an extra
            // `tmux list-clients` + `list-panes -a` round-trip.
            if tmuxService.panes.contains(where: { $0.paneId == paneID }) {
                windowManager.updatePaneStates(from: tmuxService.panes)
            } else {
                for attempt in 0..<PaneSurfaceRetry.attempts {
                    let panes = await tmuxService.refreshPanes()
                    windowManager.updatePaneStates(from: panes)
                    if panes.contains(where: { $0.paneId == paneID }) {
                        break
                    }
                    if attempt < PaneSurfaceRetry.attempts - 1 {
                        try await Task.sleep(for: PaneSurfaceRetry.delay)
                    }
                }
            }
            if
                let captured = try? await tmuxService.captureWorkspacePane(target: paneID, expectedServerID: createdServerID),
                captured.info.sessionName == createdSessionName {
                agentModelPreferences.initialize(.init(pane: captured.identity, defaults: shortcutDefaults), hostID: "local")
                if inheritsSource, let sourcePreferences {
                    agentModelPreferences.update(sourcePreferences.hidden, for: .init(hostID: "local", windowID: captured.identity.windowID))
                }
                let sourcePane = windowManager.paneStates[source.paneID]
                let customTitle = sourcePane?.customDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
                let sourceTitle = (customTitle?.isEmpty == false ? customTitle : nil) ?? sourcePane?.windowName ?? source.sessionName
                archivedAgentTracker.recordForkLineage(
                    paneID: captured.identity.paneID,
                    runtimePaneID: paneID,
                    sourceTitle: sourceTitle,
                    sourceSessionID: source.sessionID
                )
            }
            await connectedViewerManager?.pushSessionStateToAll()
            return paneID
        }

        private func launchWorkflowForkedAgentTab(
            source: AgentForkSource,
            windowName: String?,
            titleOrigin: TmuxWindowTitleOrigin,
            prepared: RoomLaunchPreparation,
            options: AgentForkService.WorkflowForkLaunchOptions,
            inheritsSource: Bool
        ) async throws -> AgentForkService.WorkflowForkLaunchResult {
            let sourcePreferences = source.workspaceIdentity.map {
                agentModelPreferences.preferences(for: .init(hostID: "local", windowID: $0.windowID))
            }
            let shortcutDefaults = inheritsSource
                ? sourcePreferences?.defaults ?? sourcePreferences?.hidden ?? .init()
                : forkAgentModelShortcuts(pluginID: source.pluginID, providerID: options.targetProviderID)
            let vaultLaunch = try await tmuxService.prepareVaultLaunch(prepared)
            let agentLaunch = vaultLaunch.agentLaunch
            let forkPromptLaunch = Self.forkPromptLaunch(
                pluginID: source.pluginID,
                preparation: vaultLaunch.preparation,
                agentLaunchPresent: agentLaunch != nil,
                trustLease: options.trustLease
            )
            let paneID: String
            let createdSessionName: String
            let createdServerID: String
            let routedToDirectorySession: Bool
            let effectiveDir = vaultLaunch.preparation.workingDirectory ?? options.workingDirectory
            do {
                try await options.verifyBeforeLaunch()
                if let session = options.targetSession {
                    paneID = try await tmuxService.newWindow(
                        sessionName: session.sessionName,
                        workingDirectory: effectiveDir,
                        windowName: windowName,
                        titleOrigin: titleOrigin,
                        runCommand: agentLaunch?.command,
                        launchPayload: agentLaunch?.payload,
                        forceLoginShell: true,
                        expectedWorkspacePane: session.identity,
                        expectedSourcePaneID: source.paneID,
                        expectedSourceIdentity: source.workspaceIdentity,
                        creationID: options.creationID,
                        promptLaunch: forkPromptLaunch
                    )
                    createdSessionName = session.sessionName
                    createdServerID = session.identity.serverID
                    routedToDirectorySession = createdSessionName != source.sessionName
                } else {
                    let created = try await tmuxService.createOrReuseDirectoryPane(
                        workingDirectory: effectiveDir,
                        preferredBaseName: options.preferredRoomName,
                        width: 120,
                        height: 40,
                        runCommand: agentLaunch?.command,
                        launchPayload: agentLaunch?.payload,
                        firstWindowName: windowName ?? options.fallbackTitleName ?? source.pluginID,
                        firstWindowTitleOrigin: titleOrigin,
                        creationID: options.creationID,
                        expectedSourcePaneID: source.paneID,
                        expectedSourceIdentity: source.workspaceIdentity,
                        promptLaunch: forkPromptLaunch,
                        beforeCreate: options.verifyBeforeLaunch
                    )
                    paneID = created.paneId
                    createdSessionName = created.sessionName
                    createdServerID = created.serverID.isEmpty ? (source.workspaceIdentity?.serverID ?? "") : created.serverID
                    routedToDirectorySession = createdSessionName != source.sessionName
                }
                try await vaultLaunch.awaitReady()
            } catch {
                vaultLaunch.cleanup()
                throw error
            }
            recordForkCreationReceipt(ForkCreationReceipt(
                paneID: paneID,
                sessionName: createdSessionName,
                serverID: createdServerID.isEmpty ? nil : createdServerID,
                routedToDirectorySession: routedToDirectorySession
            ))
            if tmuxService.panes.contains(where: { $0.paneId == paneID }) {
                windowManager.updatePaneStates(from: tmuxService.panes)
            } else {
                for attempt in 0..<PaneSurfaceRetry.attempts {
                    let panes = await tmuxService.refreshPanes()
                    windowManager.updatePaneStates(from: panes)
                    if panes.contains(where: { $0.paneId == paneID }) {
                        break
                    }
                    if attempt < PaneSurfaceRetry.attempts - 1 {
                        try await Task.sleep(for: PaneSurfaceRetry.delay)
                    }
                }
            }
            var resolvedServerID = createdServerID
            if
                let captured = try? await tmuxService.captureWorkspacePane(
                    target: paneID,
                    expectedServerID: createdServerID.isEmpty ? nil : createdServerID
                ) {
                resolvedServerID = captured.identity.serverID
                agentModelPreferences.initialize(.init(pane: captured.identity, defaults: shortcutDefaults), hostID: "local")
                if inheritsSource, let sourcePreferences {
                    agentModelPreferences.update(sourcePreferences.hidden, for: .init(hostID: "local", windowID: captured.identity.windowID))
                }
                let sourcePane = windowManager.paneStates[source.paneID]
                let customTitle = sourcePane?.customDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
                let sourceTitle = (customTitle?.isEmpty == false ? customTitle : nil) ?? sourcePane?.windowName ?? source.sessionName
                archivedAgentTracker.recordForkLineage(
                    paneID: captured.identity.paneID,
                    runtimePaneID: paneID,
                    sourceTitle: sourceTitle,
                    sourceSessionID: source.sessionID
                )
            }
            await connectedViewerManager?.pushSessionStateToAll()
            return AgentForkService.WorkflowForkLaunchResult(
                paneID: paneID,
                serverID: resolvedServerID,
                workingDirectory: effectiveDir
            )
        }

        package func forkAgentSessionResult(
            _ request: ForkAgentSession,
            expectedWorkspacePane: WorkspacePaneIdentity? = nil,
            creationID: UUID? = nil
        ) async throws -> (paneID: String, receipt: ForkCreationReceipt?) {
            let paneID = try await agentForkService.fork(
                request,
                expectedWorkspacePane: expectedWorkspacePane,
                creationID: creationID
            )
            let receipt = request.returnToHandoffID == nil ? recentForkReceipts.removeValue(forKey: paneID) : nil
            return (paneID, receipt)
        }

        package func prepareAgentFork(
            _ source: AgentForkSource,
            expectedWorkspacePane: WorkspacePaneIdentity? = nil,
            includeHandoffPreview: Bool = true,
            awaitModelCatalog: Bool = true
        ) async throws -> AgentForkPreparation {
            try await agentForkService.prepare(
                source,
                expectedWorkspacePane: expectedWorkspacePane,
                includeHandoffPreview: includeHandoffPreview,
                awaitModelCatalog: awaitModelCatalog
            )
        }

        package func forkAgentSession(_ request: ForkAgentSession, expectedWorkspacePane: WorkspacePaneIdentity? = nil, creationID: UUID? = nil) async throws -> String {
            try await agentForkService.fork(request, expectedWorkspacePane: expectedWorkspacePane, creationID: creationID)
        }

        /// Bumped whenever the *set* of registered plugins changes (install /
        /// remove). `PluginRegistry` is `@ObservationIgnored` and not itself
        /// `@Observable`, so mutating it can't invalidate SwiftUI. Views that show
        /// the registered-plugin set (the Agents picker) read this via
        /// `agentPluginList()` so they refresh when it changes.
        public private(set) var pluginCatalogRevision = 0
        /// Bumped after settings.json is written so local Provider pickers
        /// re-read the Host-owned settings instead of showing stale choices.
        public private(set) var pluginSettingsRevision = 0

        /// The id of the most recently installed plugin, so the Agents picker can
        /// auto-select it. Set on a successful install; cleared to `nil` on remove
        /// (so reinstalling the same id after a removal still re-triggers the
        /// `onChange` selection). Observed.
        public private(set) var lastInstalledPluginID: String?

        /// Orchestrates plugin auto-update checks/installs. Created during plugin
        /// boot; nil only before startup completes.
        public private(set) var pluginUpdateManager: PluginUpdateManager?

        package var agentSettingsSelection: String?
        package let agentPluginUpdateReminders = AgentUpdateReminderStore(channel: .plugin)
        package let agentCLIUpdateReminders = AgentUpdateReminderStore(channel: .cli)
        package let ctrlXAppUpdateReminders = AgentUpdateReminderStore(channel: .app)
        package private(set) var agentPluginInstallations: AgentPluginInstallations?
        package private(set) var agentCLIInstallations: AgentCLIInstallations?
        @ObservationIgnored package let agentMaintenanceCoordinator = AgentMaintenanceCoordinator()
        package var pendingAgentCLILaunch: String?
        @ObservationIgnored private var agentPluginCheckTask: Task<Void, Never>?

        package var agentUpdateReminderInterval: AgentUpdateReminderInterval {
            get { agentPluginUpdateReminders.interval }
            set {
                agentPluginUpdateReminders.interval = newValue
                agentCLIUpdateReminders.interval = newValue
                ctrlXAppUpdateReminders.interval = newValue
            }
        }

        /// The single agent-blind event dispatcher; its sinks are wired to the
        /// local adapter methods (status/notification/app-action) below.
        /// Internal for isolated lifecycle tests without starting live ingress.
        @ObservationIgnored package var pluginDispatcher: PluginEventDispatcher?

        /// The one app-owned ingress socket server. Coexists with
        /// `hookServer`; in normal runs no frames reach it (hook bridges aren't
        /// installed to it), so the new path is exercised only by E2E/tests.
        @ObservationIgnored private var ingressSocketServer: IngressSocketServer?

        /// Mac-local OTLP/JSON receiver for Claude Code telemetry (issue #597).
        /// Loopback-only; accumulates per-session token/cost/latency and emits
        /// milestone / mode-change events. Additive to the hook channel.
        @ObservationIgnored private var otlpReceiver: OTLPReceiver?

        /// Durable cross-session cost/usage aggregation (issue #598). Persists
        /// per-(project, day) totals under the ctrlx state tree so they outlive
        /// session end and app restarts. Fed from telemetry updates; finalized on
        /// session end.
        @ObservationIgnored private var usageStore: UsageAggregationStore?

        /// Latest cross-session usage rollup for the host's own surfaces (the menu
        /// bar today-total, issue #598). Observable so those views refresh; `nil`
        /// until there's something worth showing. Viewers get their copy via
        /// `SessionStateMessage.usageOverview`, not this property.
        public private(set) var usageOverview: UsageOverview?

        /// Per-plugin log sinks (one per active plugin), retained so the host's
        /// `log()` calls keep landing in the right file.
        @ObservationIgnored private var pluginLogSinks: [String: PluginLogSink] = [:]

        /// Latest project list each plugin pushed via `PluginHost.setProjects`.
        /// Merged across plugins into `SessionStateMessage.agentProjects` by
        /// `currentAgentProjects()` on each session-state push.
        @ObservationIgnored private var pluginProjects: [String: [AgentProject]] = [:]

        #if DEBUG
            /// When `true` (E2E `--e2e-seed-projects`), `scanProjects()` returns
            /// the deterministic seed verbatim and never invokes the real cores'
            /// `refreshProjects()` — which would otherwise re-scan the host's real
            /// `~/.claude/projects` / `~/.codex/sessions` and clobber the seed when
            /// the project picker opens (`loadProjects` → `scanProjects`).
            @ObservationIgnored private var e2eSeededProjects = false
        #endif

        // MARK: - Private Services

        @ObservationIgnored
        @Dependency(APISocketServer.self) private var apiSocketServer

        /// Live router instance, created during API server setup.
        private var liveRouter: LiveAPIRequestRouter?

        private var commandExecutor: TmuxCommandExecutor?
        private var isServiceSetupComplete = false

        @ObservationIgnored
        @Dependency(TerminalNotificationService.self) package var terminalNotificationService

        /// Task for observing system wake notifications.
        @ObservationIgnored private var wakeObserverTask: Task<Void, Never>?
        @ObservationIgnored private var e2eReconnectObserverTask: Task<Void, Never>?
        @ObservationIgnored private var paneActivationTask: Task<Void, Never>?

        /// 30-minute trial-expiry monitoring loop (Task 14): refreshes
        /// `licenseManager.status` and fires any pending 48h/24h alerts.
        @ObservationIgnored private var licenseMonitorTask: Task<Void, Never>?

        /// Trailing-edge throttle for `OSC 9;4` progress pushes to viewers. Each
        /// new progress arrival cancels the pending task and schedules a fresh
        /// 150ms delay, so a stream stepping 0 → 100% in 1% increments collapses
        /// into a single relay send carrying the latest `PaneState.progress`.
        @ObservationIgnored private var pendingProgressPush: Task<Void, Never>?

        /// Throttle handle for OTEL telemetry pushes to viewers (issue #597). A
        /// true trailing throttle (not a debounce): the first event opens a 1s
        /// window and later events fold into a single push at its end (carrying
        /// the latest pane state), so a sustained burst still flushes ~1/sec
        /// instead of starving. The host's own sidebar updates synchronously via
        /// the `paneStates` assignment; only the cross-device push is throttled.
        @ObservationIgnored private var pendingTelemetryPush: Task<Void, Never>?

        @ObservationIgnored
        @Dependency(PreferencesService.self) private var preferences

        @ObservationIgnored
        @Dependency(DockIconService.self) private var dockIconService

        @ObservationIgnored
        @Dependency(SleepPreventionService.self) private var sleepPreventionService

        @ObservationIgnored
        @Dependency(DeviceNameClient.self) private var deviceNameClient

        @ObservationIgnored
        @Dependency(AccountRegistryClient.self) package var accountRegistryClient

        @ObservationIgnored
        @Dependency(VaultMetadataClient.self) package var vaultMetadataClient

        @ObservationIgnored private var auxiliaryWorkflowNavigations: [ObjectIdentifier: WeakAuxiliaryWorkflowNavigation] = [:]

        final private class WeakAuxiliaryWorkflowNavigation {
            package weak var value: AgentWorkflowNavigation?
            package init(_ value: AgentWorkflowNavigation) {
                self.value = value
            }
        }

        private let logger = Logger(label: "com.jicezeng.ctrlx.coordinator")
        private let shutdownLogger = os.Logger(subsystem: "com.jicezeng.ctrlx", category: "shutdown")

        // MARK: - Initialization

        /// Creates the AppCoordinator with default or provided settings.
        ///
        /// Synchronous initialization sets up core services. Call `setupAllServices()` asynchronously
        /// to complete service initialization and start connections.
        public init(settings: AppSettings = AppSettings(), agentBrowser: AgentBrowserService = AgentBrowserService()) {
            self.workflowNavigation = AgentWorkflowNavigation(unconfirmedStartStore: unconfirmedWorkflowStartStore)
            self.standaloneWorkflowNavigation = AgentWorkflowNavigation(unconfirmedStartStore: unconfirmedWorkflowStartStore)
            let modelPreferences = AgentModelPreferences()
            self.agentModelPreferences = modelPreferences
            self.settings = settings
            self.agentBrowser = agentBrowser
            self.licenseManager = LicenseManager(settings: settings)
            let initialBuildConfig = SwiftBuildQueueConfiguration(
                maxConcurrentJobs: settings.swiftBuildQueueMaxParallel,
                configuredCompilerJobs: settings.swiftBuildQueueCompilerJobs
            )
            let buildQueueMonitor = SwiftBuildQueueMonitor(configuration: initialBuildConfig)
            self.swiftBuildQueueMonitor = buildQueueMonitor
            self.swiftBuildQueue = SwiftBuildQueueService(
                maxConcurrentJobs: settings.swiftBuildQueueMaxParallel,
                configuredCompilerJobs: settings.swiftBuildQueueCompilerJobs,
                onSnapshotChanged: { [weak buildQueueMonitor] snapshot in
                    buildQueueMonitor?.apply(snapshot)
                }
            )

            // Create tmux service
            self.tmuxService = TmuxService(
                tmuxPath: settings.tmuxPath,
                socketPath: settings.tmuxSocket.isEmpty ? nil : settings.tmuxSocket
            )
            // Let the tmux service's `default-command` wrapper bake the
            // user's currently-selected mirror theme into the OSC 10/11
            // setters it emits. Read live so theme changes take effect for
            // the next-spawned shell without restarting the app.
            tmuxService.setThemeProvider { [settings] in settings.theme }

            // Mirror the persisted editor-override choice onto the tmux service so
            // injection is active from the first pane if the user already opted in
            // on a prior launch (issue #591).
            tmuxService.overrideVisualInShellPanes = settings.editorOverrideMode == .overrideInCtrlxSessions

            // E2E: the orchestrator passes a `--zdotdir` shim so shells spawned
            // in test panes never write to the user's real ~/.zsh_history.
            if
                let idx = CommandLine.arguments.firstIndex(of: "--zdotdir"),
                idx + 1 < CommandLine.arguments.count {
                tmuxService.zdotDirOverride = CommandLine.arguments[idx + 1]
            }

            // Create control client manager for tmux control mode
            self.controlClientManager = TmuxControlClientManager(
                tmuxPath: settings.tmuxPath,
                socketPath: settings.tmuxSocket.isEmpty ? nil : settings.tmuxSocket
            )

            // Create pane stream manager with control client manager
            self.paneStreamManager = PaneStreamManager(
                tmuxService: tmuxService,
                controlClientManager: controlClientManager,
                scrollbackLineLimit: settings.scrollbackLines
            )

            paneStreamManager.bindScrollbackPolicy(settings)

            // Create terminal stream service
            self.terminalStreamService = TerminalStreamService()

            // Create editor session manager (API server is started later in setupAllServices)
            let editorManager = EditorSessionManager()
            self.editorSessionManager = editorManager
            self.remoteEditorContentStore = RemoteEditorContentStore()
            self.markdownOpenSuggestionStore = MarkdownOpenSuggestionStore()

            // Create window manager with editor session manager
            self.windowManager = MirrorWindowManager(
                settings: settings,
                tmuxService: tmuxService,
                paneStreamManager: paneStreamManager,
                editorSessionManager: editorManager
            )
            windowManager.defersWorkspaceLayoutInitialization = true
            windowManager.onRoomInteractionUpdated = { [weak self] sessionID, sessionName, timestamp in
                guard let self else { return }
                let updated: Bool = if let sessionID {
                    self.resourceRooms.setLastUserInteraction(timestamp, id: sessionID)
                } else {
                    self.resourceRooms.setLastUserInteraction(timestamp, for: sessionName)
                }
                if updated {
                    self.refreshResourceRooms()
                }
            }

            agentNotes.onLoadCompleted = { [weak self] in
                guard let self else { return }
                self.refreshResourceRooms()
                if self.agentTabMoveCatalog != nil {
                    Task { await self.connectedViewerManager?.pushSessionStateToAll() }
                }
            }
            agentNotes.onChange = { [weak self] in
                Task {
                    self?.refreshResourceRooms()
                    await self?.connectedViewerManager?.pushSessionStateToAll()
                }
            }

            // CRITICAL: Load E2EEService synchronously from Keychain BEFORE any view rendering.
            // This prevents createPairingManager() from generating temporary keys.
            if let e2ee = try? E2EEService.loadFromKeychainSync() {
                self.e2eeService = e2ee
                self.keyPair = e2ee.storedKeyPair
            }

            // Disable macOS automatic window restoration to prevent duplicate windows on launch
            preferences.setBool(false, "NSQuitAlwaysKeepsWindows")
            AppKitDiagnostics.shared.bind(to: settings)
            settings.onSwiftBuildQueueConfigurationChanged = { [weak self] in
                self?.syncSwiftBuildQueueConfiguration()
            }
        }

        /// Pushes updated Settings queue configuration into the live build queue actor.
        public func syncSwiftBuildQueueConfiguration() {
            let maxParallel = settings.swiftBuildQueueMaxParallel
            let compilerJobs = settings.swiftBuildQueueCompilerJobs
            let queue = swiftBuildQueue
            Task {
                _ = await queue.updateConfiguration(
                    maxConcurrentJobs: maxParallel,
                    configuredCompilerJobs: compilerJobs
                )
            }
        }

        // MARK: - Public API

        /// Creates or returns the pairing manager.
        ///
        /// This is useful for SwiftUI views that need a PairingManager before async setup completes.
        /// It will create a temporary one if needed, which will be properly initialized later.
        public func getOrCreatePairingManager() -> PairingManager {
            if let manager = pairingManager {
                return manager
            }

            return createPairingManager()
        }

        /// Asks every active plugin to rescan, then returns the merged project
        /// list each plugin pushed via `host.setProjects` (spec §12). The plugin
        /// cores own scanning now (the legacy Swift scanners were deleted).
        public func scanProjects() async -> [AgentProject] {
            #if DEBUG
                // E2E determinism: return the seeded set without re-scanning the
                // host's real project dirs (which would clobber the seed).
                if e2eSeededProjects {
                    return mergedPluginProjects()
                }
            #endif
            if let registry = pluginRegistry {
                for id in Array(registry.active.keys) {
                    await registry.core(id)?.refreshProjects()
                }
            }
            return mergedPluginProjects()
        }

        /// Flattens the per-plugin project lists into one recency-sorted list.
        private func mergedPluginProjects() -> [AgentProject] {
            pluginProjects.values.flatMap { $0 }.sortedByLastUsed()
        }

        /// Sets up all services. Call this once when the app starts (e.g., from a .task modifier).
        public func setupAllServices() async {
            guard !isServiceSetupComplete else { return }
            isServiceSetupComplete = true
            agentBrowser.agentIDForPane = { [weak self] in self?.agentID(forPane: $0) }
            agentBrowser.imageTargetForPane = { [weak windowManager] paneID in
                windowManager?.paneStates[paneID].flatMap(AgentImageTarget.init(pane:))
            }
            agentBrowser.resolveSourcePane = { [tmuxService] sessionName, paneID in
                try await tmuxService.browserSourcePane(sessionName: sessionName, paneID: paneID)
            }
            hostFileTabs.resolvePane = agentBrowser.resolveSourcePane
            agentSimulator.resolveSourcePane = agentBrowser.resolveSourcePane
            hostFileTabs.projectDirectory = { [weak windowManager] paneID in
                windowManager?.paneStates[paneID]?.agentSession?.detectedProjectPath
            }
            agentBrowser.configure { [tmuxService] pid in
                try await tmuxService.agentBrowserPane(processID: pid)
            }
            agentBrowser.resolveResourceIdentity = { [weak self] owner in await self?.resourceIdentity(for: owner) }
            agentSimulator.resolveResourceIdentity = agentBrowser.resolveResourceIdentity
            agentSimulator.allowedAgentProcessNames = { [weak self] in
                guard let registry = self?.pluginRegistry, !registry.registeredIDs.isEmpty else {
                    return AgentSimulatorService.defaultProcessNames
                }
                var names = Set<String>()
                for pluginNames in registry.enabledProcessNamesByPlugin.values {
                    names.formUnion(pluginNames)
                }
                return names
            }
            agentSimulator.start(root: CtrlxPaths(stateRootOverride: Self.parseCtrlxStateRoot()).stateRoot) { [tmuxService] pid in
                @Dependency(SimulatorSystemClient.self) var system
                return try await tmuxService.agentPaneRoute(processID: pid, ancestorPIDs: system.ancestors(of: pid))
            }

            // Pre-fill the editor list on first launch with whatever is installed
            // on the host. Done here rather than in `init` so the Launch Services
            // lookups don't block app startup on MainActor; subsequent launches
            // read the persisted list (which the user may have edited), so this
            // is a one-shot.
            @Dependency(EditorClient.self) var editorClient
            await settings.seedEditorsIfEmpty(using: editorClient)

            // Sweep any leftover `ctrlx-drop-*` directories from prior
            // sessions. Each remote drop drops a per-UUID subdir under
            // `$TMPDIR`, normally short-lived: the inner pane app reads
            // the file before the user moves on. macOS does its own lazy
            // pruning, but a long-running session benefits from explicit
            // cleanup at launch so the host doesn't accumulate hundreds
            // of small folders.
            sweepStaleDropDirectories()

            // Start dock icon management (hides dock icon initially, shows when windows open)
            await dockIconService.startObserving()

            // Hook ingestion now flows through the in-process plugin runtime
            // (ingress socket → core → dispatcher → sinks). The legacy
            // HTTP `HookServerService` path is gone (spec §16).
            await initializeServices()
            await setupPluginRuntime()
            await refreshLegacyAntigravityGeminiKeyState(republish: false)
            setupArchivedAgents()
            setupAgentTabAutoTitle()
            await setupAPIServer()
            await setupWorkspaceRecovery()
            await setupWorkspaceRooms()
            await setupConnectedViewerManager()
            reconcilePendingArchivesAfterStartup()
            workspaceAgentDiscoveryComplete = true
            if let agentWorkflowService {
                Task { await agentWorkflowService.markHostStartupReady() }
            }
            if let agentScheduleService {
                Task { await agentScheduleService.markHostStartupReady() }
            }
            await handleOrbieStartupFolderTrust()
            // Start update triggers only now: setupConnectedViewerManager's
            // initial refreshPanes/detectAgentPanes pass has populated the pane
            // states that hasActiveSessions consults, so the launch-time check
            // can no longer hot-restart a sidecar under a live-but-undiscovered
            // session.
            pluginUpdateManager?.start()
            startAgentPluginVersionCheck()
            startVaultDirectoryWatcher()
            startAgentCLICheck()
            await setupViewerConnectionManager()
            await autoConnectIfConfigured()
            if let agentWorkflowService {
                Task { await agentWorkflowService.notifyStartupConnectivityReady() }
            }

            // Probe whether the user's rc files clobber CtrlX's `$VISUAL`
            // (issue #591). Detached so the ~1–10s probe never blocks launch; any
            // dialog it triggers is deferred to the first session anyway.
            switch settings.editorOverrideMode {
            case .ask:
                // Decision still pending: probe so the dialog can offer on a
                // detected conflict at the first session.
                Task { await runEditorConflictProbe() }
            case .overrideInCtrlxSessions:
                // Already injecting. Re-check whether the conflict that justified
                // it still exists — if the user has since removed `export VISUAL`
                // from their rc, the injection is now redundant and is dropped.
                Task { await reconcileOverrideAgainstProbe() }
            case .useMyEditor:
                // Never overriding, never asking — nothing to probe for.
                break
            }

            // Keep tmux metadata fresh and independently reconcile agent
            // processes at a lower cadence. The provider is read each pass so
            // plugin enable/disable changes take effect without restarting.
            windowManager.startPeriodicSessionValidation()
            windowManager.startPeriodicAgentReconciliation { [weak self] in
                self?.pluginRegistry?.processNamesByPlugin ?? [:]
            }

            // Start observing system wake notifications for reconnection
            startWakeObserver()

            // Wire terminal notification tap handling
            setupNotificationTapHandler()

            // Trial-expiry alerts (Task 14): re-check status and fire any
            // pending 48h/24h notifications every 30 minutes.
            startLicenseMonitoring()

            // E2E only: listen for test-driven "reconnect" requests that follow a
            // simulated version-override change.
            #if DEBUG
                if CommandLine.arguments.contains("--e2e-test") {
                    startE2EReconnectObserver()
                }
            #endif
        }

        /// Tears down resources that need explicit cleanup before the app
        /// exits. Disconnects all pane streams (sends `pipe-pane -t` so tmux
        /// kills the `cat > FIFO` subprocesses) and terminates every active
        /// `tmux -C` control-mode client subprocess so AppKit shutdown
        /// doesn't reparent them to launchd. See `AppShutdownDelegate` for
        /// how this is invoked.
        public func shutdown() async {
            swiftBuildQueue.beginShutdownAdmissionStop()
            stopSleepPrevention()
            stopAgentTabAutoTitle()
            orbiePanel.stop()
            completedAttentionClear.cancel()
            async let ipaShutdown: Void = shutdownStage("ipa-installer") { await IPAInstaller.shared.shutdown() }
            agentWorkflowAgentService = nil
            await shutdownStage("agent-workflows") { await stopAgentWorkflows() }
            paneActivationTask?.cancel()
            paneActivationTask = nil
            await shutdownStage("workspace-recovery") { await workspaceRecovery?.stop() }
            await shutdownStage("host-dashboard") { await hostDashboard.stop() }
            stopVaultDirectoryWatcher()
            agentPluginCheckTask?.cancel()
            agentPluginInstallations?.beginStopping()
            agentCLIInstallations?.beginStopping()
            await shutdownStage("agent-cli-installations") { await agentCLIInstallations?.stop() }
            await shutdownStage("agent-plugin-installations") { await agentPluginInstallations?.stop() }
            agentPluginCheckTask = nil
            await shutdownStage("swift-build-queue") { await swiftBuildQueue.shutdown() }
            await shutdownStage("api-socket") { await apiSocketServer.stop() }
            // Simulator commands must not consume the quit deadline before independent cleanup runs.
            async let simulatorShutdown: Void = shutdownStage("simulator") { await agentSimulator.shutdown() }
            windowManager.stopPeriodicSessionValidation()
            windowManager.stopPeriodicAgentReconciliation()
            await shutdownStage("pane-streams") { await paneStreamManager.disconnectAll() }
            await shutdownStage("tmux-control-clients") { await controlClientManager.disconnectAll() }
            await shutdownStage("local-egress-proxies") { await localEgressProxyManager.stopAll() }
            await shutdownStage("host-egress-gateway") { await hostEgressGateway.shutdownAll() }
            await shutdownStage("browser") { await agentBrowser.shutdown() }

            // Tear down the in-process plugin runtime: stop accepting ingress
            // frames, then `shutdown()` each active core via the registry.
            await shutdownStage("plugin-ingress") { await ingressSocketServer?.stop() }
            await shutdownStage("telemetry-receiver") { await otlpReceiver?.stop() }
            if let registry = pluginRegistry {
                for id in Array(registry.active.keys) {
                    await shutdownStage("plugin-runtime") { await registry.disable(id) }
                }
            }
            await simulatorShutdown
            await ipaShutdown
        }

        private func shutdownStage(_ name: String, operation: @MainActor () async -> Void) async {
            let started = ContinuousClock.now
            shutdownLogger.notice("Shutdown stage started: \(name, privacy: .public)")
            await operation()
            shutdownLogger.notice("Shutdown stage completed: \(name, privacy: .public); elapsed=\(String(describing: started.duration(to: .now)), privacy: .public)")
        }

        /// Resolves the tmux session name for a pane. Tries `paneStates` first
        /// (populated for panes the windowManager has already seen), then falls
        /// back to the live `tmuxService.panes` snapshot so events that arrive
        /// before the pane has been mirrored still get matched to a session.
        private func resolveSessionName(forPaneId paneId: String) -> String? {
            if let name = windowManager.paneStates[paneId]?.sessionName, !name.isEmpty {
                return name
            }
            return tmuxService.panes.first(where: { $0.paneId == paneId })?.sessionName
        }

        // MARK: - Editor Override (issue #591)

        /// Runs the `$VISUAL`-survival probe and caches the result. Invoked once at
        /// startup and again from the Settings "re-check" affordance.
        package func runEditorConflictProbe() async {
            let result = await tmuxService.probeVisualConflict()
            editorOverrideProbeResult = result
        }

        /// Re-runs the probe on demand (Settings "re-check now"), and — if the
        /// conflict has since been resolved (e.g. the user edited their rc files
        /// per Option 1) — clears the latch so a future genuine conflict can ask
        /// again. Also drops a now-redundant override (see
        /// `dropRedundantOverrideIfConflictResolved`).
        public func reprobeEditorConflict() async {
            await runEditorConflictProbe()
            dropRedundantOverrideIfConflictResolved()
            if editorOverrideProbeResult?.isConflict != true {
                hasPresentedEditorOverrideDialogThisLaunch = false
            }
        }

        /// Startup reconciliation for override mode: probe, then drop the override
        /// if the conflict it was opted into for is gone (issue #591).
        private func reconcileOverrideAgainstProbe() async {
            await runEditorConflictProbe()
            dropRedundantOverrideIfConflictResolved()
        }

        /// If we're injecting `export VISUAL=…` (override mode) but the probe
        /// positively confirmed the rc conflict is gone (`.intact`), the
        /// injection is redundant — CtrlX's `-e VISUAL` already wins — so fall
        /// back to `.ask` and stop typing it into every pane. A `.skipped` probe
        /// isn't proof the conflict is gone, so the override is left untouched
        /// (issue #591).
        private func dropRedundantOverrideIfConflictResolved() {
            guard
                EditorOverride.shouldDropRedundantOverride(
                    mode: settings.editorOverrideMode,
                    probe: editorOverrideProbeResult
                ) else { return }
            setEditorOverrideMode(.ask)
        }

        /// Whether the consent dialog should be offered: a conflict was detected
        /// and the user hasn't yet made a durable choice (still `.ask`), and we
        /// haven't already asked this launch.
        public var shouldOfferEditorOverrideDialog: Bool {
            settings.editorOverrideMode == .ask
                && editorOverrideProbeResult?.isConflict == true
                && !hasPresentedEditorOverrideDialogThisLaunch
        }

        /// Presents the consent dialog if it's warranted. Called whenever a
        /// session appears or the probe finishes, so it shows on whichever
        /// happens last — but only once there's a local session, so "Ctrl-G" has
        /// context (issue #591 §2).
        public func maybePresentEditorOverrideDialog() {
            guard shouldOfferEditorOverrideDialog else { return }
            guard !tmuxService.sessions.isEmpty else { return }
            hasPresentedEditorOverrideDialogThisLaunch = true
            isShowingEditorOverrideDialog = true
        }

        /// Applies a durable editor-override choice (from the dialog or Settings):
        /// persists it and reflects it onto the tmux service, injecting into
        /// existing shell panes when turning the override on.
        public func setEditorOverrideMode(_ mode: EditorOverrideMode) {
            settings.editorOverrideMode = mode
            let active = mode == .overrideInCtrlxSessions
            tmuxService.overrideVisualInShellPanes = active
            if active {
                Task { await tmuxService.injectVisualOverrideIntoExistingShellPanes() }
            } else {
                tmuxService.clearInjectedOverrideTracking()
            }
        }

        #if DEBUG
            /// Preview/test seam: seed the probe result without running the live
            /// tmux probe, so SwiftUI previews can render the consent dialog
            /// (`EditorOverrideDialog`) in a realistic conflict state (issue #591).
            package func setEditorOverrideProbeResultForPreview(_ result: VisualProbeResult?) {
                editorOverrideProbeResult = result
            }
        #endif

        // MARK: - In-Process Plugin Runtime Setup (additive)

        /// Constructs and starts the agent-blind in-process plugin runtime
        /// alongside the existing `HookServerService` path (spec §4–§9). This
        /// path is ADDITIVE: both ingestion paths coexist. In normal runs no
        /// frames hit the ingress socket (hook bridges aren't installed to it),
        /// so there is no double-processing; the new path is exercised only by
        /// E2E/tests writing to the socket.
        ///
        /// Wires the dispatcher's local sinks (state → `MirrorWindowManager`,
        /// notification → `TerminalNotificationService`, auto-approve → the owning
        /// core's `deliverResponse`, app actions → markdown suggestions / pane
        /// close) and the host's send sinks (text/keys → `TmuxService`, projects →
        /// `pluginProjects`). The open response form rides `AgentSession.state`, so
        /// it travels in the `agent_session_status` push and the `SessionStateMessage`
        /// snapshot automatically — there is no separate form transport. The inbound
        /// `agent_response_submission` routes back to the owning core's
        /// `deliverResponse` (wired in `setupConnectedViewerManager`). State forwards
        /// as `agent_session_status` and notifications forward to the iOS push path.
        private func setupPluginRuntime() async {
            let paths = CtrlxPaths(stateRootOverride: Self.parseCtrlxStateRoot())
            paths.ensureBaseDirectories()
            ctrlxPaths = paths

            // One-shot migration of legacy per-agent settings → per-plugin
            // settings.json, before cores read them via PluginEnv.settings (§11).
            PluginSettingsMigration.runIfNeeded(paths: paths, preferences: preferences)

            // OTEL telemetry receiver (issue #597): a loopback OTLP/JSON listener
            // that augments the hook channel with per-session token/cost/latency,
            // commit/PR milestones, and permission-mode changes. Started BEFORE
            // any plugin enables (and before any pane can be created) so the
            // port it actually bound — the preferred port, or a fallback
            // candidate when that one was taken — is published as
            // `OTLPReceiver.advertisedPort` by the time `makePluginEnv` and
            // `TmuxService`'s env injection read it. Failure to bind every
            // candidate is non-fatal — the hook channel is unaffected, agents
            // simply get no OTEL config, and the meter stays empty.
            await setupOTLPReceiver()

            // Dispatcher: fan PluginEvents out to local app behavior.
            let dispatcher = PluginEventDispatcher(
                onState: { [weak self] pluginID, sessionID, state, tmuxPane, projectPath, permissionMode in
                    await self?.handlePluginState(
                        pluginID: pluginID,
                        sessionID: sessionID,
                        state: state,
                        tmuxPane: tmuxPane,
                        projectPath: projectPath,
                        permissionMode: permissionMode
                    )
                    // (handlePluginState also forwards agent_session_status to iOS;
                    // the open form rides AgentSession.state so it's in the snapshot.)
                },
                onNotification: { [weak self] pluginID, paneID, notification, state in
                    await self?.handlePluginNotification(
                        notification,
                        paneId: paneID,
                        pluginID: pluginID,
                        formState: state
                    )
                    // (handlePluginNotification also forwards the push to iOS,
                    // baking the action-button context when a form is open.)
                },
                onQuestions: { [weak self] event in
                    await self?.handlePluginQuestions(event)
                },
                onAutoApprove: { [weak self] pluginID, sessionID, requestID in
                    // Yolo auto-approve (spec §6): the dispatcher already decided the
                    // permission is auto-approvable on a yolo pane, kept the session
                    // working, and suppressed the notification. Deliver the approval
                    // to the owning core.
                    await self?.deliverPluginResponse(
                        pluginID: pluginID,
                        sessionID: sessionID,
                        requestID: requestID,
                        response: .permission(decision: .allow, appliedSuggestionID: nil),
                        requiresOpenForm: false,
                        automatic: true
                    ) ?? false
                },
                onAppAction: { [weak self] action, event, peer, origin in
                    await self?.handlePluginAppAction(action, event: event, peer: peer, origin: origin)
                },
                isYoloModeEnabled: { [weak self] paneID in
                    await MainActor.run {
                        guard let self, self.currentPluginEventIsValid else { return false }
                        return self.windowManager.isYoloModeEnabled(for: paneID)
                    }
                },
                onWorkflow: { [weak self] event, peer in
                    await self?.handleAgentWorkflowEvent(event, peer: peer)
                },
                onUnconfirmedSubmission: { [weak self] event, peer in
                    await self?.handleAgentWorkflowEvent(event, peer: peer, unconfirmedSubmission: true)
                },
                shouldSuppressAgentCompletion: { [weak self] event, peer in
                    await self?.suppressesWorkflowAgentCompletion(event, peer: peer) ?? false
                },
                onSessionTitleChanged: { [weak self] event, peer in
                    await self?.handleAdvisorySessionTitleChanged(event, peer: peer)
                },
                nativePermissionCheck: { [weak self] event, request, eligible in
                    await self?.windowManager.nativePermissionDecision(event, request: request, eligible: eligible) ?? false
                },
                withCurrentEvent: { [weak self] event, peer, recordSequence, operation in
                    await self?.withCurrentPluginEvent(event, peer: peer, recordSequence: recordSequence, operation: operation) ?? false
                }
            )
            pluginDispatcher = dispatcher

            // Registry + per-plugin enable.
            let registry = PluginRegistry()
            pluginRegistry = registry
            tmuxService.terminalCodexArguments = { [weak registry] in
                await registry?.terminalCodexLaunchArguments() ?? []
            }
            tmuxService.terminalTraexArguments = { [weak registry] in
                await registry?.terminalTraexLaunchArguments() ?? []
            }
            tmuxService.terminalAntigravityArguments = { [weak registry] in
                registry?.terminalAntigravityLaunchArguments() ?? []
            }

            // Provide paths to the registry before enabling any sidecar (needed to
            // build PluginRootLayout for SidecarPluginCore construction).
            registry.attachPaths(paths)

            // Ensure the folder-drop plugins directory exists.
            paths.ensurePluginsDir()

            var pluginIDs = ["claude-code", "codex", "traex", "pi", "antigravity", "opencode"]
            #if DEBUG
                if CommandLine.arguments.contains("--e2e-test") {
                    pluginIDs.append("echo")
                }
            #endif

            for id in pluginIDs {
                paths.ensurePluginStateDir(id)
                let host = makePluginHost(id: id, dispatcher: dispatcher, paths: paths)
                await registry.enable(id, host: host, makeEnv: { makePluginEnv(id: id, registry: registry, paths: paths) })
                if let failure = registry.failedInit[id] {
                    logger.warning("Plugin '\(id)' left disabled: \(failure)")
                }
            }

            // Load the existing registry BEFORE discovery so url-installed plugins
            // are not downgraded to folder-source on restart.
            let loadedRegistry = PluginRegistryStore.load(paths.registryPath)

            // Discover folder-dropped sidecar plugins under ~/.ctrlx/plugins/.
            // Each valid sidecar is registered, its state dir is materialized, and
            // it is enabled. Failures are non-fatal: a bad sidecar is logged and
            // skipped so it never blocks startup.
            let folderDropped = PluginInstaller.discoverFolderDropped(pluginsDir: paths.pluginsDir)
            for (manifest, root) in folderDropped {
                let id = manifest.id
                // Preserve url-source metadata when a prior URL-install entry exists.
                let resolved = PluginInstaller.resolveRegistryEntry(
                    discoveredID: id,
                    manifest: manifest,
                    loaded: loadedRegistry
                )
                registry.registerSidecar(manifest: manifest, root: root, source: resolved.source)
                paths.ensurePluginStateDir(id)
                let host = makePluginHost(id: id, dispatcher: dispatcher, paths: paths)
                await registry.enable(id, host: host, makeEnv: { makePluginEnv(id: id, registry: registry, paths: paths) })
                if let failure = registry.failedInit[id] {
                    logger.warning("Sidecar plugin '\(id)' left disabled: \(failure)")
                }
            }

            // Every plugin (bundled + folder-dropped) is now enabled; hand the
            // declared OTLP namespaces to the receiver (issue #617). The receiver
            // started before discovery, so the table is pushed here rather than
            // injected at its construction.
            await refreshOTLPPluginNamespaces()

            // Persist registry.json: one entry per known plugin (bundled or folder/url).
            // Merge so a .url entry is never downgraded to .folder or stripped of urls.
            // Best-effort — a write failure must never block startup.
            let cliEntries = registry.listEntries()
            let entries = cliEntries.compactMap { cliEntry -> PluginRegistryEntry? in
                guard let manifest = registry.manifest(cliEntry.id) else { return nil }
                return PluginInstaller.registryEntry(
                    cliEntry: cliEntry,
                    manifest: manifest,
                    prior: loadedRegistry.plugins.first(where: { $0.id == cliEntry.id })
                )
            }
            let registryFile = PluginRegistryFile(schemaVersion: 1, plugins: entries)
            try? PluginRegistryStore.save(registryFile, to: paths.registryPath)

            // Plugin auto-update orchestration (spec 2026-07-25). Automatic
            // triggers are off in e2e so scenarios drive checks deterministically,
            // and the registry/check/install callbacks answer from the e2e stubs
            // below (`e2eUpdatableRegistry` / `e2ePendingUpdate`) — the real
            // pipeline is HTTPS-only, which a scenario can't serve.
            let updateManager = PluginUpdateManager(
                callbacks: PluginUpdateManager.Callbacks(
                    loadRegistry: { [weak self] in
                        guard let self, let paths = ctrlxPaths else {
                            return PluginRegistryFile(schemaVersion: 1, plugins: [])
                        }
                        let file = PluginRegistryStore.load(paths.registryPath)
                        guard isE2ETest else { return file }
                        return Self.e2eUpdatableRegistry(file)
                    },
                    saveRegistry: { [weak self] file in
                        guard let paths = self?.ctrlxPaths else { return }
                        try? PluginRegistryStore.save(file, to: paths.registryPath)
                    },
                    checkUpdates: { [weak self] entries in
                        if self?.isE2ETest == true {
                            return (entries.compactMap(Self.e2ePendingUpdate(for:)), true)
                        }
                        return await PluginUpdateChecker.checkDetailed(entries, session: URLSession.shared)
                    },
                    checkUpdate: { [weak self] entry in
                        if self?.isE2ETest == true {
                            return Self.e2ePendingUpdate(for: entry)
                        }
                        return try await PluginUpdateChecker.checkOne(entry, session: URLSession.shared)
                    },
                    installFromURL: { [weak self] url in
                        guard let self else { return .failure(.invalidSchema) }
                        // No download for the e2e fixture — the real pipeline is
                        // HTTPS-only, so its "install" is reported as done and the
                        // apply path continues into the hot-restart + bridge-refresh
                        // steps. Scoped to the fixture's own manifest URL: any other
                        // URL still goes through the real installer.
                        if isE2ETest, url == Self.e2eUpdateManifestURL {
                            return .success(.installed(id: Self.e2eUpdatablePluginID))
                        }
                        // selectInUI: false — a background update must not yank
                        // the Agents picker to the updated plugin mid-edit.
                        // postInstall: false — the apply flow calling this runs
                        // the post-install steps itself on the same queued run.
                        return await installPluginFromURL(
                            url, trustConfirmed: true, selectInUI: false, postInstall: false
                        )
                    },
                    hasActiveSessions: { [weak self] id in
                        self?.windowManager.sortedSessions.contains { $0.pluginID == id } ?? false
                    },
                    isPluginEnabled: { [weak self] id in
                        self?.pluginRegistry?.isEnabled(id) ?? false
                    },
                    disablePlugin: { [weak self] id in
                        _ = await self?.disablePluginViaCLI(id)
                    },
                    enablePlugin: { [weak self] id in
                        await self?.enablePluginViaCLI(id) == true
                    },
                    installStatus: { [weak self] id, root in
                        await self?.pluginInstallStatus(id: id, configRoot: root) ?? .agentUnavailable
                    },
                    installBridge: { [weak self] id, root in
                        await self?.installPlugin(id: id, configRoot: root)
                    },
                    additionalConfigFolders: { [weak self] id in
                        guard let self else { return [] }
                        return SidecarPluginSettings.decode(from: self.pluginSettingsData(id: id))
                            .additionalConfigFolders
                    },
                    displayName: { [weak self] id in
                        self?.pluginRegistry?.manifest(id)?.displayName ?? id
                    },
                    currentAppVersion: { VersionCompatibility.currentAppVersion },
                    notify: { body in
                        @Dependency(PluginUpdateNotificationService.self) var notificationService
                        notificationService.showUpdateNotification(body)
                    },
                    checkAgentCLIUpdates: { [weak self] in
                        self?.agentCLIInstallations?.refresh()
                    },
                    checkCtrlXAppUpdate: { [weak self] in
                        await self?.ctrlXAppUpdateService.refresh()
                    }
                ),
                automaticTriggersEnabled: !isE2ETest
            )
            pluginUpdateManager = updateManager
            // NOTE: start() is deliberately deferred to the boot sequence, after
            // setupConnectedViewerManager() has populated windowManager's pane
            // states — the launch-time check's hasActiveSessions consult would
            // otherwise race initial agent-pane discovery and hot-restart a
            // sidecar underneath live sessions.

            // Preserve authenticated SessionStart evidence even before the first
            // pane/catalog refresh. The ingress consumer may run immediately.
            await setupAgentWorkflows()

            do {
                @Dependency(AgentPluginResourceClient.self) var resources
                guard let root = Bundle.main.resourceURL else { throw CocoaError(.fileNoSuchFile) }
                try await resources.publishSessionSkills(root.appendingPathComponent("plugin/ctrlx/skills"), paths.ingressSocketPath.deletingLastPathComponent())
            } catch {
                logger.error("Could not publish SessionStart skills: \(error)")
            }

            // Ingress socket: route frames by pluginID to the enabled core.
            let server = IngressSocketServer(
                socketPath: paths.ingressSocketPath.path,
                coreLookup: { [weak registry] pluginID in
                    await MainActor.run { registry?.core(pluginID) }
                },
                dispatcher: dispatcher,
                timingLog: { [weak self] line in
                    Task {
                        let sink = await self?.pluginLogSinks["antigravity"]
                        await sink?.append(line)
                    }
                },
                onControlIdentityUpdated: { [weak self] in
                    await MainActor.run {
                        guard let self else { return }
                        if self.windowManager.refreshAgentControlTargets() {
                            Task { await self.connectedViewerManager?.pushSessionStateToAll() }
                        }
                    }
                }
            )
            do {
                try await server.start()
                ingressSocketServer = server
                logger.info("Plugin ingress socket listening at \(paths.ingressSocketPath.path)")
            } catch {
                ingressSocketServer = nil
                logger.error("Failed to start plugin ingress socket: \(error)")
            }

            // E2E project-list determinism (spec §17.3). The per-agent in-memory
            // scanners that used to seed a fixed project set were deleted in the
            // plugin-system flip; restore the same deterministic set via the
            // plugin path by pushing it through the host's setProjects sink so
            // project-list / project-search scenarios stay stable. Gated to
            // DEBUG + `--e2e-test --e2e-seed-projects`; never affects real runs.
            #if DEBUG
                if
                    CommandLine.arguments.contains("--e2e-test"),
                    CommandLine.arguments.contains("--e2e-seed-projects") {
                    seedE2EDeterministicProjects()
                }
            #endif
        }

        package var isAgentIngressReady: Bool {
            ingressSocketServer != nil
        }

        package func synchronizeAgentIngress() async throws {
            guard let ingressSocketServer else { throw AgentWorkflowInspectionUnavailable() }
            do { try await ingressSocketServer.waitForPendingFrames() }
            catch is CancellationError {
                try Task.checkCancellation()
                throw AgentWorkflowInspectionUnavailable()
            }
        }

        package func synchronizeWorkflowEvents(_ invocationID: UUID, allowingStoppedReplay: Bool = false) async throws {
            guard let ingressSocketServer, let agentWorkflowEvents else {
                throw AgentWorkflowError("Workflow event processing is unavailable on this Host.")
            }
            try await ingressSocketServer.waitForPendingFrames()
            try await agentWorkflowEvents.requireVerifiedSubmission(invocationID, allowingStoppedReplay: allowingStoppedReplay)
        }

        #if DEBUG
            /// Seed the fixed E2E project set through the plugin path, tagged by
            /// pluginID exactly as the live scanners would (one Codex-tagged
            /// project sorting first + twelve Claude projects). Sorting is by
            /// name (all `lastUsed == nil`), matching the scenarios' expectations.
            /// The Codex project name avoids the substring "Codex" so the picker's
            /// "Codex" badge assertion can't match the project name itself.
            private func seedE2EDeterministicProjects() {
                let claudeNames = [
                    "AlphaProject", "BetaProject", "GammaService", "DeltaApp",
                    "EpsilonHub", "IotaWeb", "KappaCli", "MuShell",
                    "NuRunner", "SigmaLib", "TauNode", "ZetaCore",
                ]
                let claudeProjects = claudeNames.map { name in
                    AgentProject(name: name, path: "/Users/test/\(name)", pluginID: "claude-code")
                }
                pluginProjects["claude-code"] = claudeProjects
                pluginProjects["codex"] = [
                    AgentProject(
                        name: "AaaOpenAIApp",
                        path: "/Users/test/AaaOpenAIApp",
                        pluginID: "codex"
                    ),
                ]
                e2eSeededProjects = true
            }
        #endif

        /// Builds the `LivePluginHost` for `id`, retaining its log sink so the
        /// host's `log()` calls keep landing in the right file. Shared by initial
        /// startup and the CLI `plugin enable` re-enable path.
        private func makePluginHost(
            id: String,
            dispatcher: PluginEventDispatcher,
            paths: CtrlxPaths
        ) -> LivePluginHost {
            let logSink = PluginLogSink(logFileURL: paths.pluginLogPath(id))
            pluginLogSinks[id] = logSink
            return LivePluginHost(
                pluginID: id,
                dispatcher: dispatcher,
                logSink: logSink,
                onSetProjects: { [weak self] pluginID, projects in
                    await self?.handlePluginSetProjects(pluginID: pluginID, projects: projects)
                },
                onSendText: { [weak self] pluginID, sessionID, text in
                    await self?.handlePluginSendText(pluginID: pluginID, sessionID: sessionID, text: text)
                },
                onSendKeys: { [weak self] pluginID, sessionID, keys in
                    _ = await self?.handlePluginSendKeys(pluginID: pluginID, sessionID: sessionID, keys: keys)
                },
                onNativeFormKeys: { [weak self] pluginID, sessionID, keys in
                    await self?.handlePluginSendKeys(pluginID: pluginID, sessionID: sessionID, keys: keys) ?? .notWritten
                },
                onPermissionKeys: { [weak self] pluginID, sessionID, keys in
                    await self?.handlePluginSendKeys(pluginID: pluginID, sessionID: sessionID, keys: keys) == .delivered
                },
                onAgentPanes: { [weak self] pluginID in
                    await self?.handlePluginAgentPanes(pluginID: pluginID)
                },
                captureObservedPeer: { [weak self] origin in await self?.captureObservedPluginPeer(origin) },
                captureTerminal: { [weak self] paneID in
                    guard let self, let pane = await self.windowManager.paneStates[paneID], pane.agentSession?.pluginID == id, let identity = pane.workspaceIdentity else { return nil }
                    do {
                        let capture = try await self.tmuxService.captureAgentTerminal(paneID: paneID, identity: identity)
                        return capture.inCopyMode ? nil : capture.plainLines
                    } catch { return nil }
                },
                captureOrigin: { [weak self] paneID in
                    await self?.capturePluginEventOrigin(pluginID: id, paneID: paneID)
                },
                captureInvocation: { [weak self] origin in
                    await self?.capturePluginProcessInvocation(origin)
                }
            )
        }

        /// Backs `PluginHost.agentPanesIfAvailable()` — the tmux panes currently running
        /// `pluginID`'s agent process (manifest `process_names`). A core uses this
        /// to detect its agent exiting a pane without a lifecycle hook (Codex has
        /// no `SessionEnd`). Reuses the same detection the SessionEnd kill-poll
        /// trusts, scoped to the calling plugin so it stays agent-blind.
        private func handlePluginAgentPanes(pluginID: String) async -> [String]? {
            guard let names = pluginRegistry?.processNamesByPlugin[pluginID] else { return nil }
            guard
                let detected = await tmuxService.detectAgentPanesIfAvailable(
                    processNamesByPlugin: [pluginID: names]
                ) else { return nil }
            return Array(detected.keys)
        }

        @discardableResult
        package func refreshAgentCommandIdentity() async -> [String: TmuxService.DetectedAgentPane]? {
            guard let processNames = pluginRegistry?.processNamesByPlugin else { return nil }
            return await windowManager.refreshDetectedAgentSessions(
                processNamesByPlugin: processNames, refreshSnapshot: true
            )
        }

        /// Builds the `PluginEnv` for `id`. `pluginRoot` is the bundled
        /// `plugins/<id>` directory; falls back to the state dir when a plugin
        /// (e.g. echo) ships no manifest so `enable` can still construct the core
        /// via the factory table.
        /// Reads raw plugin `settings.json` bytes for plugin initialization / reload.
        /// Returns empty `Data()` ONLY when the file genuinely does not exist (`ENOENT`);
        /// an existing 0-byte or unreadable file returns a non-empty invalid JSON payload
        /// so strict plugin decoders fail closed instead of treating corruption as fresh install.
        package func pluginSettingsPayloadForRuntime(id: String, paths: CtrlxPaths) -> Data {
            if let committed = pendingPluginSettings[id] {
                guard let data = committed else { return Data() }
                return data.isEmpty ? Data(" ".utf8) : data
            }
            let url = paths.pluginSettingsPath(id)
            do {
                let data = try Data(contentsOf: url)
                return data.isEmpty ? Data(" ".utf8) : data
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return Data()
            } catch let error as POSIXError where error.code == .ENOENT {
                return Data()
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
                    return Data()
                }
                if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
                    return Data()
                }
                return Data(" ".utf8)
            }
        }

        private func makePluginEnv(
            id: String,
            registry: PluginRegistry,
            paths: CtrlxPaths
        ) -> PluginEnv {
            let pluginRoot = registry.pluginRoot(id) ?? paths.pluginStateDir(id)
            let settingsData = pluginSettingsPayloadForRuntime(id: id, paths: paths)
            // Marketplace source resolution:
            //   • Sidecar (folder-drop): check for a `marketplace/` subdir inside the
            //     plugin root; fall back to the root itself when absent.
            //   • Bundled in-process: marketplace dirs live in the app's main bundle
            //     Resources (plugin/ for Claude, plugin/codex/ for Codex).
            let marketplaceSource: URL
            if registry.manifests[id]?.runtime == .sidecar {
                let candidate = pluginRoot.appendingPathComponent("marketplace", isDirectory: true)
                marketplaceSource = FileManager.default.fileExists(atPath: candidate.path)
                    ? candidate
                    : pluginRoot
            } else {
                let resources = Bundle.main.resourceURL ?? URL(fileURLWithPath: ".")
                marketplaceSource = switch id {
                case "codex": resources.appendingPathComponent("plugin/codex")
                case "traex": resources.appendingPathComponent("plugin/traex")
                default: resources.appendingPathComponent("plugin")
                }
            }
            return PluginEnv(
                pluginRoot: pluginRoot,
                stateDir: paths.pluginStateDir(id),
                appVersion: VersionCompatibility.currentAppVersion,
                settings: settingsData,
                marketplaceSource: marketplaceSource,
                // The port the receiver ACTUALLY bound (shared with the env
                // injection in `TmuxService`), so a core that configures OTEL
                // through its agent's own config (Codex) targets the same loopback
                // receiver Claude's `OTEL_*` env vars point at (issue #602) — even
                // when the preferred port was taken and a fallback candidate won.
                // `setupOTLPReceiver()` runs at the top of `setupPluginRuntime()`,
                // ahead of every `registry.enable`, so the bind has settled by the
                // time any plugin env is built. `nil` when every candidate port was
                // taken: the core then skips OTEL config entirely instead of
                // pointing its agent at a dead (or foreign) endpoint.
                otlpReceiverEndpoint: OTLPReceiver.advertisedPort
                    .flatMap { URL(string: "http://127.0.0.1:\($0)") }
            )
        }

        // MARK: - Plugin runtime CLI support (spec §14)

        /// Enable a plugin by id (CLI `plugin enable`). Constructs + initializes
        /// the core via the registry, building a fresh host/env. Returns `nil`
        /// when `id` isn't a registered plugin; otherwise the resulting enabled
        /// state. Idempotent: a no-op when already enabled.
        package func enablePluginViaCLI(_ id: String) async -> Bool? {
            guard
                let registry = pluginRegistry,
                let dispatcher = pluginDispatcher,
                let paths = ctrlxPaths
            else {
                return nil
            }
            return await registry.withPluginOperation(id) {
                guard registry.isRegistered(id) else { return nil }
                paths.ensurePluginStateDir(id)
                let host = makePluginHost(id: id, dispatcher: dispatcher, paths: paths)
                let env = makePluginEnv(id: id, registry: registry, paths: paths)
                await registry.enableCore(id, host: host, env: env)
                // Publish lifecycle changes before the next operation for this plugin.
                await connectedViewerManager?.pushPluginPresentationsToAll(pluginPresentations())
                await refreshOTLPPluginNamespaces()
                return registry.isEnabled(id)
            }
        }

        /// Disable a plugin by id (CLI `plugin disable`). `shutdown()`s the core
        /// and leaves files in place. Returns `nil` for an unregistered id;
        /// otherwise the resulting enabled state (always `false`).
        package func disablePluginViaCLI(_ id: String) async -> Bool? {
            guard let registry = pluginRegistry else { return nil }
            return await registry.withPluginOperation(id) {
                guard registry.isRegistered(id) else { return nil }
                await registry.disableCore(id)
                // Drop disabled projects before a queued enable can publish replacements.
                pluginProjects.removeValue(forKey: id)
                await connectedViewerManager?.pushPluginPresentationsToAll(pluginPresentations())
                await connectedViewerManager?.pushSessionStateToAll()
                await refreshOTLPPluginNamespaces()
                return registry.isEnabled(id)
            }
        }

        // MARK: - URL install / remove / update-check (Task 14 — thin wrappers)

        /// Thin wrapper: delegates all logic to `PluginInstaller.install` and
        /// supplies the registry, paths, session, and host/env factories from
        /// coordinator state. Not unit-tested directly — integration / E2E covered.
        /// `selectInUI: false` suppresses the `lastInstalledPluginID` bump so a
        /// background auto-update doesn't yank the Agents picker (and discard
        /// in-progress form edits) over to the updated plugin.
        ///
        /// `postInstall: false` skips the manager's `finishReinstall` hook —
        /// only for calls made FROM the manager's own apply flow, which runs
        /// those post-install steps itself (and would deadlock its run queue
        /// if this scheduled a second, chained run mid-apply).
        public func installPluginFromURL(
            _ url: URL,
            trustConfirmed: Bool,
            selectInUI: Bool = true,
            postInstall: Bool = true
        ) async -> Result<PluginInstaller.InstallOutcome, InstallError> {
            guard
                let registry = pluginRegistry, let paths = ctrlxPaths,
                let dispatcher = pluginDispatcher else {
                return .failure(.invalidSchema)
            }
            let preexistingIDs = Set(PluginRegistryStore.load(paths.registryPath).plugins.map(\.id))
            let result = await PluginInstaller.install(
                manifestURL: url,
                trustConfirmed: trustConfirmed,
                registry: registry,
                paths: paths,
                session: URLSession.shared,
                makeHost: { [weak self] id -> any PluginHost in
                    guard let self else {
                        return LivePluginHost(pluginID: id, dispatcher: dispatcher, logSink: PluginLogSink(logFileURL: paths.pluginLogPath(id)))
                    }
                    return self.makePluginHost(id: id, dispatcher: dispatcher, paths: paths)
                },
                makeEnv: { [weak self] id in
                    guard let self else {
                        return PluginEnv(
                            pluginRoot: paths.pluginInstallDir(id),
                            stateDir: paths.pluginStateDir(id),
                            appVersion: VersionCompatibility.currentAppVersion,
                            settings: Data(),
                            marketplaceSource: paths.pluginInstallDir(id)
                        )
                    }
                    return self.makePluginEnv(id: id, registry: registry, paths: paths)
                }
            )
            if case let .success(.installed(installedID)) = result {
                pluginCatalogRevision += 1
                if selectInUI {
                    lastInstalledPluginID = installedID
                }
                // The installer enabled the new plugin; refresh the OTLP
                // namespace table so its declared telemetry classifies (issue #617).
                await refreshOTLPPluginNamespaces()
                // Replacing an already-installed plugin (Review… trust sheet,
                // CLI `plugin install`, Add Plugin sheet) leaves the OLD
                // sidecar running and the agent-side bridges stale — the
                // installer's enable step early-returns for an active plugin.
                // Hand post-install to the manager: hot-restart if idle +
                // bridge refresh, else the deferred needsBridgeRefresh flag.
                if postInstall, preexistingIDs.contains(installedID) {
                    pluginUpdateManager?.finishReinstall(installedID)
                }
            }
            return result
        }

        /// Thin wrapper: delegates all logic to `PluginInstaller.installFromZip`.
        /// Mirrors `installPluginFromURL` but installs from a local `.zip` bundle the
        /// user chose (no network fetch, no SHA-256 pin). Not unit-tested directly.
        public func installPluginFromZip(
            _ zip: URL,
            trustConfirmed: Bool
        ) async -> Result<PluginInstaller.InstallOutcome, InstallError> {
            guard
                let registry = pluginRegistry, let paths = ctrlxPaths,
                let dispatcher = pluginDispatcher else {
                return .failure(.invalidSchema)
            }
            let preexistingIDs = Set(PluginRegistryStore.load(paths.registryPath).plugins.map(\.id))
            let result = await PluginInstaller.installFromZip(
                zip: zip,
                trustConfirmed: trustConfirmed,
                registry: registry,
                paths: paths,
                makeHost: { [weak self] id -> any PluginHost in
                    guard let self else {
                        return LivePluginHost(pluginID: id, dispatcher: dispatcher, logSink: PluginLogSink(logFileURL: paths.pluginLogPath(id)))
                    }
                    return self.makePluginHost(id: id, dispatcher: dispatcher, paths: paths)
                },
                makeEnv: { [weak self] id in
                    guard let self else {
                        return PluginEnv(
                            pluginRoot: paths.pluginInstallDir(id),
                            stateDir: paths.pluginStateDir(id),
                            appVersion: VersionCompatibility.currentAppVersion,
                            settings: Data(),
                            marketplaceSource: paths.pluginInstallDir(id)
                        )
                    }
                    return self.makePluginEnv(id: id, registry: registry, paths: paths)
                }
            )
            if case let .success(.installed(installedID)) = result {
                pluginCatalogRevision += 1
                lastInstalledPluginID = installedID
                await refreshOTLPPluginNamespaces()
                // Same reinstall-over-running-plugin gap as the URL path.
                if preexistingIDs.contains(installedID) {
                    pluginUpdateManager?.finishReinstall(installedID)
                }
            }
            return result
        }

        /// Thin wrapper: delegates all logic to `PluginInstaller.remove`.
        /// Not unit-tested directly — integration / E2E covered.
        public func removePlugin(
            id: String,
            deleteState: Bool
        ) async -> Result<Void, InstallError> {
            guard let registry = pluginRegistry, let paths = ctrlxPaths else {
                return .failure(.notInstalled)
            }
            let result = await PluginInstaller.remove(
                id: id,
                deleteState: deleteState,
                registry: registry,
                paths: paths
            )
            if case .success = result {
                pluginCatalogRevision += 1
                // Clear so a later reinstall of the same id re-fires onChange.
                lastInstalledPluginID = nil
                // The removed plugin's namespace must stop classifying (issue #617).
                await refreshOTLPPluginNamespaces()
            }
            return result
        }

        /// Thin wrapper: reads the registry file from disk and delegates to
        /// `PluginUpdateChecker.check`. Not unit-tested directly.
        public func checkPluginUpdates() async -> [PluginUpdate] {
            guard let paths = ctrlxPaths else { return [] }
            let registryFile = PluginRegistryStore.load(paths.registryPath)
            return await PluginUpdateChecker.check(registryFile.plugins, session: URLSession.shared)
        }

        /// Build the `plugin.info` envelope for `id` (CLI `plugin info`). Returns
        /// `nil` for an unregistered id.
        package func pluginInfoViaCLI(_ id: String) async -> [String: JSONValue]? {
            guard let registry = pluginRegistry, registry.isRegistered(id) else { return nil }
            let manifest = registry.manifest(id)
            let logPath = ctrlxPaths?.pluginLogPath(id).path ?? ""
            let stateBytes = ctrlxPaths.map { Self.directorySize($0.pluginStateDir(id)) } ?? 0

            var result: [String: JSONValue] = [
                "id": .string(id),
                "version": .string(manifest?.version ?? ""),
                "enabled": .bool(registry.isEnabled(id)),
                "failedInit": registry.failedInitError(id).map { .string($0) } ?? .null,
                "source": .string("bundled"),
                "logPath": .string(logPath),
                "stateDirBytes": .int(stateBytes),
            ]
            if let manifest {
                result["manifest"] = Self.manifestJSON(manifest)
            }
            return result
        }

        /// Build the `plugin.logs` envelope for `id` (CLI `plugin logs`). Returns
        /// the last `lines` lines of the plugin's log file (all lines when
        /// `lines` is `nil`), or `nil` for an unregistered id. A missing log file
        /// yields an empty `lines` array (not an error) — the plugin simply
        /// hasn't logged yet.
        package func pluginLogsViaCLI(_ id: String, lines: Int?) async -> [String: JSONValue]? {
            guard let registry = pluginRegistry, registry.isRegistered(id) else { return nil }
            guard let paths = ctrlxPaths else {
                return ["logPath": .string(""), "lines": .array([])]
            }
            let logURL = paths.pluginLogPath(id)
            let allLines: [String]
            if let content = try? String(contentsOf: logURL, encoding: .utf8) {
                // Drop a single trailing empty element from the final newline so a
                // 3-line file reports 3 lines, not 4.
                var split = content.components(separatedBy: "\n")
                if split.last == "" {
                    split.removeLast()
                }
                allLines = split
            } else {
                allLines = []
            }
            let tail: [String]
            if let lines, lines >= 0, lines < allLines.count {
                tail = Array(allLines.suffix(lines))
            } else {
                tail = allLines
            }
            return [
                "logPath": .string(logURL.path),
                "lines": .array(tail.map { .string($0) }),
            ]
        }

        /// Dispatch a direct core-method `call` (CLI `plugin call`). `enable` and
        /// `disable` are handled here (they need the app-built host/env); all
        /// other methods route into the active core via the registry.
        package func pluginCallViaCLI(
            _ id: String,
            method: String,
            json: String?,
            configRoot: String? = nil
        ) async -> LiveAPIRequestRouter.PluginCallResult {
            guard let registry = pluginRegistry, registry.isRegistered(id) else {
                return .unknownPlugin
            }
            switch method {
            case "enable":
                let enabled = await enablePluginViaCLI(id) ?? false
                return .ok(result: enabled ? "enabled" : "failed-init")
            case "disable":
                _ = await disablePluginViaCLI(id)
                return .ok(result: "disabled")
            default:
                switch await registry.callCore(id, method: method, json: json, configRoot: configRoot) {
                case let .ok(result): return .ok(result: result)
                case .notEnabled: return .notEnabled
                case let .unknownMethod(name): return .unknownMethod(name)
                case let .failed(message): return .failed(message)
                }
            }
        }

        /// Recursively sum the byte sizes of regular files under `url`.
        /// Best-effort and trap-free; an unreadable tree reports `0`.
        private static func directorySize(_ url: URL) -> Int {
            let fm = FileManager.default
            guard
                let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
                )
            else {
                return 0
            }
            var total = 0
            for case let fileURL as URL in enumerator {
                guard
                    let values = try? fileURL.resourceValues(
                        forKeys: [.fileSizeKey, .isRegularFileKey]
                    ),
                    values.isRegularFile == true,
                    let size = values.fileSize
                else {
                    continue
                }
                total += size
            }
            return total
        }

        /// Encode a `PluginManifest` into a JSONValue tree for the `plugin.info`
        /// response (snake_case keys matching the on-disk manifest schema §10).
        private static func manifestJSON(_ manifest: PluginManifest) -> JSONValue {
            var ui: [String: JSONValue] = ["color": .string(manifest.color)]
            if let icon = manifest.ui.icon {
                ui["icon"] = .string(icon)
            }
            return .object([
                "schema_version": .int(manifest.schemaVersion),
                "id": .string(manifest.id),
                "display_name": .string(manifest.displayName),
                "short_name": .string(manifest.shortName),
                "version": .string(manifest.version),
                "process_names": .array(manifest.processNames.map { .string($0) }),
                "runtime": .string(manifest.runtime.rawValue),
                "ui": .object(ui),
            ])
        }

        /// Parses the optional `--ctrlx-state-root <path>` launch argument
        /// (E2E state isolation). Returns the override URL, or `nil` for the
        /// default `~/.ctrlx` layout.
        private static func parseCtrlxStateRoot() -> URL? {
            let args = CommandLine.arguments
            guard
                let flagIndex = args.firstIndex(of: "--ctrlx-state-root"),
                flagIndex + 1 < args.count
            else {
                return nil
            }
            let path = args[flagIndex + 1]
            guard !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }

        // MARK: - Agents settings tab support

        /// One row of the segmented agent picker. `Identifiable` so the settings
        /// tab can drive it directly through `ForEach` (P2-T5).
        public struct AgentPluginEntry: Identifiable, Sendable, Equatable {
            public let id: String
            public let name: String

            public init(id: String, name: String) {
                self.id = id
                self.name = name
            }
        }

        // The id of the test-only `echo` reference plugin. `EchoPluginCore` lives
        // behind `#if DEBUG`, so its id is mirrored as a literal for Release where
        // echo is never registered anyway (the filter is then a harmless no-op).
        #if DEBUG
            private static let echoPluginID = EchoPluginCore.pluginID
        #else
            private static let echoPluginID = "echo"
        #endif

        /// Display rows in the preferred Agent settings order. Excludes
        /// `echo`, the test-only reference plugin (DEBUG/E2E builds only).
        public func agentPluginList() -> [AgentPluginEntry] {
            // Register an observation dependency so a view body that calls this
            // re-renders when a plugin is installed/removed (the registry the list
            // is derived from is @ObservationIgnored — see pluginCatalogRevision).
            _ = pluginCatalogRevision
            guard let registry = pluginRegistry else { return [] }
            let preferred = ["codex", "claude-code", "antigravity", "opencode", "pi", "traex"]
            return registry.registeredIDs
                .filter { $0 != Self.echoPluginID }
                .map { AgentPluginEntry(id: $0, name: registry.manifest($0)?.displayName ?? $0) }
                .sorted {
                    let lhs = preferred.firstIndex(of: $0.id) ?? preferred.count
                    let rhs = preferred.firstIndex(of: $1.id) ?? preferred.count
                    return lhs == rhs ? $0.id < $1.id : lhs < rhs
                }
        }

        package static func defaultsToOfficialProvider(for pluginID: String) -> Bool {
            pluginID == CodexPluginCore.pluginID
                || pluginID == ClaudeCodePluginCore.pluginID
                || pluginID == AntigravityPluginCore.pluginID
        }

        /// Launch choices for this Mac. Provider metadata comes from the same
        /// settings the remote presentation uses, so local and Viewer pickers
        /// cannot drift.
        public func localAgentLaunchAgents() -> [RoomLaunchAgent] {
            _ = pluginSettingsRevision
            guard let registry = pluginRegistry else { return [] }
            return registry.active.keys.compactMap { id in
                guard let manifest = registry.manifest(id) else { return nil }
                let providers = agentProviderPresentation(id: id)
                return RoomLaunchAgent(
                    id: id,
                    name: manifest.displayName,
                    providers: providers.options,
                    defaultProviderID: providers.defaultProviderID,
                    defaultsToOfficialProvider: Self.defaultsToOfficialProvider(for: id)
                )
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }

        /// Returns `true` when `id` was registered via the factory table (i.e. ships
        /// with the app). URL-installed and folder-dropped plugins return `false`.
        public func isBundledPlugin(id: String) -> Bool {
            guard let registry = pluginRegistry else { return true }
            let entry = registry.listEntries().first { $0.id == id }
            return entry?.source == "bundled"
        }

        /// The default config-root a sidecar plugin declares in its manifest
        /// (`sidecar.default_config_root`), shown as the non-removable root row in
        /// the Agents settings tab. `nil` for plugins that don't declare one.
        public func pluginDefaultConfigRoot(id: String) -> String? {
            pluginRegistry?.manifest(id)?.sidecar?.defaultConfigRoot
        }

        /// Raw settings.json bytes for a plugin (empty Data if none yet).
        public func pluginSettingsData(id: String) -> Data {
            if let committed = pendingPluginSettings[id] {
                return committed ?? Data()
            }
            guard let paths = ctrlxPaths else { return Data() }
            return (try? Data(contentsOf: paths.pluginSettingsPath(id))) ?? Data()
        }

        /// Reads raw settings.json bytes strictly, returning `nil` ONLY when the
        /// file genuinely does not exist (`ENOENT`). Permission or I/O failures
        /// throw so destructive operations never mistake an unreadable file for
        /// an empty default configuration.
        package func readPluginSettingsDataStrict(id: String) throws -> Data? {
            if let committed = pendingPluginSettings[id] {
                return committed
            }
            guard let paths = ctrlxPaths else {
                throw AgentProviderError("Plugin state not initialised")
            }
            return try readPluginSettingsDataStrict(id: id, paths: paths)
        }

        /// Same strict semantics as `readPluginSettingsDataStrict(id:)`, returning
        /// `nil` before `ctrlxPaths` is configured (e.g., isolated unit-test harnesses).
        package func readPluginSettingsDataStrictIfConfigured(id: String) throws -> Data? {
            if let committed = pendingPluginSettings[id] {
                return committed
            }
            guard let paths = ctrlxPaths else {
                return nil
            }
            return try readPluginSettingsDataStrict(id: id, paths: paths)
        }

        private func readPluginSettingsDataStrict(id: String, paths: CtrlxPaths) throws -> Data? {
            let url = paths.pluginSettingsPath(id)
            do {
                return try Data(contentsOf: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return nil
            } catch let error as POSIXError where error.code == .ENOENT {
                return nil
            } catch {
                let nsError = error as NSError
                if
                    (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError)
                    || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT)) {
                    return nil
                }
                throw error
            }
        }

        /// Serialize each plugin's write/apply/publication so an older async apply
        /// cannot overwrite a newer save. Rejected settings restore the previous file.
        @discardableResult
        public func setPluginSettings(id: String, _ data: Data) async -> String? {
            await withPluginOperation(id) { await savePluginSettings(id: id, data) }
        }

        /// Serializes reading the latest committed settings, transforming them,
        /// and saving/applying the result within the plugin's operation queue so
        /// concurrent settings saves never overwrite defaults or providers updated
        /// by an earlier in-flight operation.
        @discardableResult
        public func updatePluginSettings(
            id: String,
            transform: @MainActor (_ committedData: Data) -> Data
        ) async -> String? {
            await withPluginOperation(id) {
                let committedData = self.pluginSettingsData(id: id)
                let updated = transform(committedData)
                return await self.savePluginSettings(id: id, updated)
            }
        }

        package func withPluginOperation<Value: Sendable>(_ id: String, operation: @MainActor () async throws -> Value) async rethrows -> Value {
            if let registry = pluginRegistry {
                return try await registry.withPluginOperation(id, operation: operation)
            }
            return try await operation()
        }

        package func adoptAgentCLICommand(_ agent: InstallableAgentCLI, path: String, expectedCommand: String) async throws {
            try await withPluginOperation(agent.id) {
                let data = pluginSettingsData(id: agent.id)
                let updated = try AgentCLICommandSettings.adopting(path, expectedCommand: expectedCommand, agent: agent, data: data)
                if let error = await savePluginSettings(id: agent.id, updated) {
                    throw AgentCLIError(message: error)
                }
            }
        }

        package func savePluginSettings(id: String, _ data: Data) async -> String? {
            guard let paths = ctrlxPaths else { return "Plugin state not initialised" }
            let url = paths.pluginSettingsPath(id)
            let previous: Data?
            do {
                previous = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: url, options: .atomic)
            } catch {
                return String(describing: error)
            }
            // Menus and Viewer presentations must not read the unconfirmed file
            // while the core is validating/synchronizing its native configuration.
            pendingPluginSettings[id] = previous
            defer { pendingPluginSettings.removeValue(forKey: id) }
            if let core = pluginRegistry?.core(id) {
                let result: SettingsResult
                if let maintenance = core as? any AgentPluginMaintenance, maintenance.serializesConfigRoots {
                    do {
                        result = try await agentMaintenanceCoordinator.withExclusive("plugin-serial:\(id)") {
                            try Task.checkCancellation()
                            return await core.applySettings(data)
                        }
                    } catch {
                        result = .error(field: "settings", message: "Plugin settings update was cancelled.")
                    }
                } else {
                    result = await core.applySettings(data)
                }
                if case let .error(_, message) = result {
                    do {
                        if let previous {
                            try previous.write(to: url, options: .atomic)
                        } else {
                            try FileManager.default.removeItem(at: url)
                        }
                    } catch {
                        return "\(message) The previous plugin settings could not be restored: \(error.localizedDescription)"
                    }
                    return message
                }
            }
            pendingPluginSettings.removeValue(forKey: id)
            agentModelCatalogCache.invalidate(pluginID: id)
            pluginSettingsRevision += 1
            // Provider choices/defaults travel in plugin presentations. Republish
            // them so already-connected Viewers update without reconnecting.
            await connectedViewerManager?.pushPluginPresentationsToAll(pluginPresentations())
            return nil
        }

        private func pluginPresentations() -> [PluginPresentation] {
            guard let registry = pluginRegistry else { return [] }
            return registry.presentations().map { presentation in
                let providers = agentProviderPresentation(id: presentation.id)
                guard !providers.options.isEmpty else { return presentation }
                return presentation.withProviders(
                    providers.options,
                    defaultProviderID: providers.defaultProviderID,
                    defaultsToOfficialProvider: Self.defaultsToOfficialProvider(for: presentation.id)
                )
            }
        }

        package func bumpPluginSettingsAndRepublish() async {
            agentModelCatalogCache.invalidateAll()
            pluginSettingsRevision += 1
            await connectedViewerManager?.pushPluginPresentationsToAll(pluginPresentations())
        }

        package func agentProviderPresentation(id: String) -> (options: [AgentProviderOption], defaultProviderID: String?) {
            switch id {
            case CodexPluginCore.pluginID,
                 ClaudeCodePluginCore.pluginID,
                 AntigravityPluginCore.pluginID:
                return enrichedProviderPresentation(id: id)
            case "traex":
                let settings = CodexDistribution.traex.settings(from: pluginSettingsData(id: id))
                let options = settings.providerOptions.filter { $0.id != CodexSettings.builtInProviderID }
                let defaultID = settings.resolvedDefaultProviderID.flatMap { value in
                    options.contains { $0.id == value } ? value : nil
                }
                return (options, defaultID)
            default:
                return ([], nil)
            }
        }

        /// Deterministic install-status overrides for `--e2e-test`, keyed by
        /// `"<id>|<configRoot>"`. Keeps the Agents tab side-effect-free and stable
        /// in e2e (no real `claude`/`codex plugin` shell-out against the tester's
        /// own config). Empty / unused in production.
        private var e2eInstallStatus: [String: PluginInstallStatus] = [:]
        package let isE2ETest = CommandLine.arguments.contains("--e2e-test")

        private func e2eInstallKey(_ id: String, _ configRoot: String?) -> String {
            "\(id)|\(configRoot ?? "")"
        }

        /// The staged sidecar fixture (`macStageSidecarFixture`) that E2E presents
        /// as URL-installed so the Agents "Updates" section, Check Now, and the
        /// restart banner are drivable. The real update pipeline is HTTPS-only by
        /// design, so a scenario can never exercise it against a live host; the
        /// registry entry is rewritten and the check/install callbacks answer from
        /// here instead. Only this one id is affected — a dedicated id, so the
        /// other fixture-staging scenarios keep seeing an honest `.folder` entry
        /// with no Updates section.
        private static let e2eUpdatablePluginID = "update-test-sidecar"

        /// The version the synthetic pending update reports for that fixture.
        private static let e2eUpdateNewVersion = "9.9.9"

        /// The manifest URL stamped onto the fixture's registry entry. It is also
        /// the only URL the stubbed `installFromURL` answers for, so any other URL
        /// (a genuinely `.url`-installed plugin, a CLI `plugin update --apply`)
        /// still goes through the real installer instead of being handed a
        /// fabricated success under this fixture's id.
        private static let e2eUpdateManifestURL = URL(
            string: "https://e2e.invalid/\(e2eUpdatablePluginID)/plugin.json"
        )

        /// Present the staged fixture as URL-installed (`source: .url` + a
        /// manifest URL) so `PluginUpdateManager.isUpdatable` is true for it. Any
        /// persisted `autoUpdate` / `needsBridgeRefresh` is carried over, so the
        /// toggle and the busy-defer flag still round-trip through the real
        /// registry file. A no-op when the fixture isn't staged — every other E2E
        /// scenario sees the registry exactly as written.
        private static func e2eUpdatableRegistry(_ file: PluginRegistryFile) -> PluginRegistryFile {
            var file = file
            guard let index = file.plugins.firstIndex(where: { $0.id == e2eUpdatablePluginID }) else {
                return file
            }
            let prior = file.plugins[index]
            file.plugins[index] = PluginRegistryEntry(
                id: prior.id,
                version: prior.version,
                source: .url,
                runtime: prior.runtime,
                enabled: prior.enabled,
                manifestURL: e2eUpdateManifestURL,
                bundleURL: prior.bundleURL,
                bundleSHA256: prior.bundleSHA256,
                autoUpdate: prior.autoUpdate,
                needsBridgeRefresh: prior.needsBridgeRefresh
            )
            return file
        }

        /// The synthetic pending update for the staged fixture: a newer version
        /// served from the same host, so the apply path runs end to end (a
        /// `sourceChanged` update would stop at the manual Review flow).
        private static func e2ePendingUpdate(for entry: PluginRegistryEntry) -> PluginUpdate? {
            guard entry.id == e2eUpdatablePluginID else { return nil }
            return PluginUpdate(
                id: entry.id,
                currentVersion: entry.version,
                newVersion: e2eUpdateNewVersion,
                sourceChanged: false
            )
        }

        /// Ensure a plugin's core is enabled, then query its install status for
        /// the given config root (nil = default location).
        public func pluginInstallStatus(id: String, configRoot: String?) async -> PluginInstallStatus {
            if isE2ETest {
                return e2eInstallStatus[e2eInstallKey(id, configRoot)] ?? .notInstalled
            }
            guard let core = await enabledCore(id) else { return .agentUnavailable }
            if let maintenance = core as? any AgentPluginMaintenance, maintenance.serializesConfigRoots {
                do {
                    return try await agentMaintenanceCoordinator.withExclusive("plugin-serial:\(id)") {
                        try Task.checkCancellation()
                        return await core.installStatus(configRoot: configRoot)
                    }
                } catch {
                    return .agentUnavailable
                }
            }
            return await core.installStatus(configRoot: configRoot)
        }

        private func startAgentCLICheck() {
            guard !isE2ETest, agentCLIInstallations == nil else { return }
            let installations = AgentCLIInstallations(
                reminders: agentCLIUpdateReminders,
                coordinator: agentMaintenanceCoordinator,
                command: { [weak self] agent in
                    let data = self?.pluginSettingsData(id: agent.id) ?? Data()
                    return AgentCLICommandSettings.command(in: data, agent: agent)
                },
                useInstalledCommand: { [weak self] agent, path, expectedCommand in
                    guard let self else { throw CancellationError() }
                    try await adoptAgentCLICommand(agent, path: path, expectedCommand: expectedCommand)
                }
            )
            agentCLIInstallations = installations
            installations.start()
        }

        private func startAgentPluginVersionCheck() {
            guard !isE2ETest, agentPluginInstallations == nil, let registry = pluginRegistry else { return }
            let installations = AgentPluginInstallations(
                reminders: agentPluginUpdateReminders,
                coordinator: agentMaintenanceCoordinator
            ) { [weak self] id in
                await self?.enabledCore(id) as? any AgentPluginMaintenance
            }
            agentPluginInstallations = installations
            // Only check enabled, local built-ins; never enable a disabled plugin
            // or contact a remote Host as a side effect of startup.
            let accountRegistry = AccountRegistry()
            let locations = registry.active.keys.sorted().flatMap { id -> [AgentPluginLocation] in
                guard registry.core(id) is any AgentPluginMaintenance else { return [] }
                var roots = SidecarPluginSettings.decode(from: pluginSettingsData(id: id)).additionalConfigFolders
                if ManagedAccountPlugin(rawValue: id) != nil {
                    roots += accountRegistry.allManagedRoots(for: id).map(\.path)
                    if id == CodexPluginCore.pluginID {
                        let cleanAPI = accountRegistry.codexCleanAPIDirectory.path
                        if FileManager.default.fileExists(atPath: cleanAPI) {
                            roots.append(cleanAPI)
                        }
                    }
                }
                return [AgentPluginLocation(pluginID: id, configRoot: nil)]
                    + Array(Set(roots)).sorted().map { AgentPluginLocation(pluginID: id, configRoot: $0) }
            }
            agentPluginCheckTask = Task {
                await installations.checkAtStartup(locations)
                for plugin in ManagedAccountPlugin.allCases {
                    await self.reconcileManagedAccountHooks(for: plugin.pluginID)
                }
            }
        }

        /// Install a plugin for a config root via the enabled core.
        /// Returns `nil` on success, or an error string on failure.
        public func installPlugin(id: String, configRoot: String?) async -> String? {
            if isE2ETest {
                e2eInstallStatus[e2eInstallKey(id, configRoot)] = .installed(version: "e2e")
                return nil
            }
            guard let core = await enabledCore(id) else { return "Plugin not available" }
            do {
                if let maintenance = core as? any AgentPluginMaintenance, maintenance.serializesConfigRoots {
                    try await agentMaintenanceCoordinator.withAgentShared(id) { [agentMaintenanceCoordinator] in
                        try await agentMaintenanceCoordinator.withExclusive("plugin-serial:\(id)") {
                            try Task.checkCancellation()
                            _ = try await core.install(configRoot: configRoot)
                        }
                    }
                } else {
                    _ = try await core.install(configRoot: configRoot)
                }
                return nil
            } catch {
                return String(describing: error)
            }
        }

        /// Uninstall a plugin for a config root via the enabled core.
        /// Returns `nil` on success, or an error string on failure.
        public func uninstallPlugin(id: String, configRoot: String?) async -> String? {
            if isE2ETest {
                e2eInstallStatus[e2eInstallKey(id, configRoot)] = .notInstalled
                return nil
            }
            guard let core = await enabledCore(id) else { return "Plugin not available" }
            do {
                if let maintenance = core as? any AgentPluginMaintenance, maintenance.serializesConfigRoots {
                    try await agentMaintenanceCoordinator.withAgentShared(id) { [agentMaintenanceCoordinator] in
                        try await agentMaintenanceCoordinator.withExclusive("plugin-serial:\(id)") {
                            try Task.checkCancellation()
                            try await core.uninstall(configRoot: configRoot)
                        }
                    }
                } else {
                    try await core.uninstall(configRoot: configRoot)
                }
                return nil
            } catch {
                return String(describing: error)
            }
        }

        /// Returns the already-enabled core for `id`, enabling it on demand when
        /// it isn't active yet (plugins are normally enabled at startup; this is
        /// defensive for the rare case where startup enable failed). Enabling via
        /// `enablePluginViaCLI` also re-pushes the plugin presentation set to all
        /// connected viewers as a side effect of the enabled-set change.
        private func enabledCore(_ id: String) async -> (any PluginCore)? {
            guard let registry = pluginRegistry else { return nil }
            if let core = registry.core(id) {
                return core
            }
            _ = await enablePluginViaCLI(id)
            return registry.core(id)
        }

        // MARK: - Plugin Runtime Local Sinks

        /// StateSink → reflect the plugin's `AgentState` onto the pane's session
        /// (the sole state driver), then forward a high-frequency
        /// `agent_session_status` push to iOS and refresh the full session state.
        /// The open response form rides `state`, so it travels in both pushes
        /// without a separate transport.
        private func handlePluginState(
            pluginID: String,
            sessionID: String,
            state: AgentState,
            tmuxPane: String?,
            projectPath: String?,
            permissionMode: String?
        ) async {
            guard currentPluginEventIsValid else {
                AntigravityHookTiming.current?.record(.stateRejected)
                return
            }
            let wasAwaitingReplies = if let paneID = tmuxPane, case .awaitingReplies = windowManager.paneStates[paneID]?.agentSession?.state {
                true
            } else {
                false
            }
            let previousSessionID = tmuxPane.flatMap { windowManager.paneStates[$0]?.claudeSessionID }
            windowManager.applyState(
                pluginID: pluginID,
                sessionID: sessionID,
                state: state,
                tmuxPane: tmuxPane,
                projectPath: projectPath,
                permissionMode: permissionMode,
                completionTurn: AgentEventContext.current?.completionTurn
            )
            AntigravityHookTiming.current?.record(.stateApplied, state: state)
            if let paneID = tmuxPane, let names = pluginRegistry?.processNamesByPlugin {
                // Identity persistence must not hold up live status or notification delivery.
                Task { [weak windowManager] in
                    await windowManager?.rememberAgentSessionIdentity(forPane: paneID, processNamesByPlugin: names)
                }
            }
            // Issue #598: when the agent finishes a turn, snapshot a recap card
            // from the accumulated telemetry. Only when there's real telemetry to
            // show; `applyState` already cleared any prior recap if a new turn
            // started instead.
            if
                let paneId = tmuxPane, !paneId.isEmpty,
                case let .doneWorking(summary) = state,
                let telemetry = windowManager.paneStates[paneId]?.telemetry,
                telemetry.tokensUsed > 0 {
                let recap = SessionRecap(
                    telemetry: telemetry,
                    projectName: windowManager.paneStates[paneId]?.agentSession?.displayName,
                    summary: summary,
                    isFinal: false
                )
                windowManager.applyRecap(recap, forPane: paneId)
            }
            let broadcast = tmuxPane.flatMap { paneId -> (completionTurn: PluginWorkflowTurn?, completionID: UUID?, followUpState: AgentState?)? in
                guard !paneId.isEmpty else { return nil }
                return windowManager.preparePluginStatusBroadcast(
                    paneId: paneId,
                    state: state,
                    isAppActive: NSApp?.isActive == true
                )
            }
            // High-frequency per-session update to iOS (spec §7.2). Keyed by the
            // pane, matching how the session is keyed locally. When Mac already
            // acknowledged a completion synchronously, atomically enqueue
            // `.doneWorking(summary)` followed by `.idle` so every Viewer version
            // updates (or clears) its last-turn summary and immediately converges
            // to idle with zero snapshot duplication.
            if let paneId = tmuxPane, windowManager.paneStates[paneId]?.sessionName.isEmpty == false {
                await connectedViewerManager?.sendAgentSessionStatusToAll(
                    sessionId: paneId,
                    pluginId: pluginID,
                    state: state,
                    followUpState: broadcast?.followUpState,
                    completionTurn: broadcast?.completionTurn,
                    completionID: broadcast?.completionID,
                    conversationID: windowManager.paneStates[paneId]?.claudeSessionID
                )
            }
            if let paneID = tmuxPane, !paneID.isEmpty {
                await clearWorkflowApprovalNotificationsIfNeeded(forPane: paneID)
            }
            await windowManager.reconcileResolvedQuestions(forPane: tmuxPane)
            if wasAwaitingReplies, state.openForm == nil, let paneID = tmuxPane, !paneID.isEmpty {
                await clearWorkflowResolvedQuestionIfNeeded(forPane: paneID)
            }
            await connectedViewerManager?.pushSessionStateToAll()
            if let paneID = tmuxPane, !paneID.isEmpty {
                let shouldTriggerAutoTitle: Bool = switch state {
                case .doneWorking,
                     .idle:
                    true
                default:
                    previousSessionID != sessionID
                }
                if shouldTriggerAutoTitle {
                    agentTabAutoTitleCoordinator?.scheduleForPane(paneID, withFollowUpRechecks: true)
                }
            }
            // The two pushes above only reach *connected* viewers over the live
            // WebSocket. When this state change CLEARS attention (the agent
            // resumed on its own, or the user answered in the Mac terminal while
            // the app was backgrounded), a disconnected phone gets nothing — so
            // its app-icon badge would stay stuck at the old count. Send the
            // lowered badge over the silent-push path so APNs carries it down.
            await broadcastBadgeDecreaseIfNeeded()
        }

        /// Pushes the host's pending-attention count to viewers as a silent
        /// badge update *only when it has dropped* (see
        /// `MirrorWindowManager.pendingCountDecrease`). Needs-attention increases
        /// ride their own notification's alert push; a clear has no notification,
        /// so this is the only signal that brings the iOS badge back down.
        package func broadcastBadgeDecreaseIfNeeded() async {
            guard let badge = windowManager.pendingCountDecrease() else { return }
            await connectedViewerManager?.broadcastBadgeUpdate(badge: badge)
        }

        private func handlePluginQuestions(_ event: PluginEvent) async {
            guard currentPluginEventIsValid else { return }
            windowManager.applyQuestions(event)
            let reconciled = await windowManager.reconcileResolvedQuestions(forPane: event.tmuxPane)
            if
                let paneID = event.tmuxPane,
                event.notification?.isQuestion != true,
                event.allQuestionsResolved == true || event.resolvedQuestionIDs?.isEmpty == false || reconciled {
                await clearWorkflowResolvedQuestionIfNeeded(forPane: paneID)
            }
            await connectedViewerManager?.pushSessionStateToAll()
            await broadcastBadgeDecreaseIfNeeded()
        }

        /// NotificationSink → format the pane context and event copy once for
        /// Mac desktop notifications and paired viewers via the
        /// encrypted APNs path for iOS and live socket for Mac Viewers.
        /// When `formState` carries an open permission/question form, an
        /// action-button context is baked into the push so iOS can answer
        /// straight from the notification (issue #710) — but only for
        /// sessions bound to a tracked pane: the submission guard routes
        /// answers via `paneStates[sessionId]`, so a pane-less session's
        /// buttons could never deliver (every answer would drop as stale).
        private func handlePluginNotification(
            _ notification: NotificationSpec,
            paneId: String?,
            pluginID: String? = nil,
            formState: AgentState? = nil
        ) async {
            guard currentPluginEventIsValid else { return }
            if
                notification.kind == .progress, notification.isQuestion != true, formState?.openForm == nil, let paneId,
                let pane = windowManager.paneStates[paneId], let agentID = agentID(forPane: paneId),
                let runtimeID = pane.agentSession?.processRuntimeID, let conversationID = pane.claudeSessionID,
                let store = agentWorkflowStore {
                do {
                    if try await orbiters?.ownsScheduledProgress(agentID: agentID, runtimeID: runtimeID, conversationID: conversationID, pane: pane) == true {
                        return
                    }
                    if try await agentMessages?.store.isDelegatedProgress(agentID: agentID, runtimeID: runtimeID, conversationID: conversationID) == true {
                        return
                    }
                    if try await store.suppressesProgressNotifications(agentID: agentID, runtimeID: runtimeID, conversationID: conversationID) {
                        return
                    }
                } catch {
                    logger.error("Could not check tracked progress notifications: \(error)")
                }
            }
            guard currentPluginEventIsValid else { return }
            if
                notification.isQuestion == true, let questionID = notification.questionID, let paneId,
                windowManager.paneStates[paneId]?.agentSession?.pendingQuestionIDs?.contains(questionID) != true {
                return
            }
            if
                pluginID == "codex", notification.isQuestion == true,
                let paneId, paneId.hasPrefix("%"), let questionID = notification.questionID,
                tmuxService.recordCodexQuestion(paneID: paneId, questionID: questionID) {
                windowManager.recordCodexQuestion(paneID: paneId, questionID: questionID)
                await connectedViewerManager?.pushSessionStateToAll()
            }
            guard currentPluginEventIsValid else { return }
            let isQuestion: Bool = if case .awaitingReplies = formState {
                true
            } else {
                notification.isQuestion == true || notification.kind == .question
            }
            var action: NotificationActionContext?
            if
                let formState, let pluginID, let paneId,
                windowManager.paneStates[paneId] != nil {
                action = NotificationActionContext.make(
                    state: formState,
                    sessionId: paneId,
                    pluginId: pluginID,
                    agent: self.agentID(forPane: paneId).flatMap { id in windowManager.paneStates[paneId].flatMap { AgentNotificationBinding(agentID: id, pane: $0) } }
                )
            }
            let paneState = paneId.flatMap { windowManager.paneStates[$0] }
            let agentID = self.agentID(forPane: paneId)
            var workflowContext: AgentWorkflowStore.NotificationContext?
            if
                isQuestion || formState?.openForm != nil,
                let store = agentWorkflowStore, let agentID, let paneState,
                let runtimeID = paneState.agentSession?.processRuntimeID,
                let conversationID = paneState.claudeSessionID {
                do {
                    workflowContext = try await store.notificationContext(agentID: agentID, runtimeID: runtimeID, conversationID: conversationID)
                    guard currentPluginEventIsValid else { return }
                } catch {
                    logger.error("Could not associate workflow attention: \(error)")
                }
            }
            guard currentPluginEventIsValid else { return }
            let ownerPlugin = pluginID ?? paneState?.agentSession?.pluginID
            let presentation = AgentNotificationPresentation(
                notification: notification, state: formState, paneState: paneState,
                hostName: deviceNameClient.current(),
                agentName: ownerPlugin.flatMap { pluginRegistry?.manifest($0)?.displayName } ?? "Agent",
                agentID: agentID, workflowName: workflowContext?.run.definition.name, nodeName: workflowContext?.nodeName,
                workflow: workflowContext?.target
            )
            if
                let workflowContext, let formState, let requestID = formState.openForm?.requestID, !isQuestion,
                let store = agentWorkflowStore {
                let activeApprovalID = paneId.flatMap { activeWorkflowApprovalRequestID(for: windowManager.paneStates[$0]?.agentSession?.state) }
                guard activeApprovalID == requestID else { return }
                do {
                    let recorded = try await store.recordApprovalNotification(context: workflowContext, requestID: requestID, body: presentation.body, action: action)
                    if
                        recorded, let paneId,
                        activeWorkflowApprovalRequestID(for: windowManager.paneStates[paneId]?.agentSession?.state) != requestID {
                        await clearWorkflowApprovalNotificationsIfNeeded(forPane: paneId, agentID: agentID)
                    }
                    if recorded {
                        return
                    }
                } catch {
                    logger.error("Could not associate workflow approval: \(error)")
                }
            }
            guard
                currentPluginEventIsValid,
                windowManager.shouldDeliverPluginNotification(formState: formState, isQuestion: isQuestion, paneId: paneId) else { return }
            await deliverNotification(presentation, paneID: paneId, action: action, isQuestion: isQuestion)
        }

        package func deliverNotification(
            _ presentation: AgentNotificationPresentation, paneID: String?,
            action: NotificationActionContext? = nil, isQuestion: Bool = false
        ) async {
            // Stamp the real pane id so tapping the banner navigates to the
            // originating session; fall back to "system" only when the event
            // carries no pane (e.g. a ctrlx-cli notify with no target).
            terminalNotificationService.showNotification(paneID ?? "system", presentation, nil)
            await connectedViewerManager?.sendCustomPushNotificationToAll(
                title: presentation.title,
                subtitle: presentation.subtitle,
                body: presentation.body,
                paneId: paneID,
                action: action,
                isQuestion: isQuestion ? true : nil,
                agentID: presentation.agentID,
                eventType: presentation.eventType,
                orbiter: presentation.orbiter,
                workflow: presentation.workflow,
                schedule: presentation.schedule,
                stableEventID: presentation.stableEventID
            )
        }

        // MARK: - OTEL Telemetry (issue #597)

        /// Builds the Mac-local OTLP receiver and starts it, wiring its three
        /// content-free signals into the app: telemetry → stamp the joined pane,
        /// milestones → one-shot notifications, mode changes → stamp the pane.
        private func setupOTLPReceiver() async {
            // Durable cross-session usage store (issue #598). Lives in the ctrlx
            // state tree so it shares the E2E redirect and survives restarts.
            let stateRoot = (ctrlxPaths ?? CtrlxPaths()).stateRoot
            let store = UsageAggregationStore(
                fileURL: stateRoot.appendingPathComponent("usage-aggregates.json")
            )
            usageStore = store
            usageOverview = await currentUsageOverview()

            let receiver = OTLPReceiver(
                port: OTLPReceiver.preferredPort,
                onTelemetry: { [weak self] sessionID, telemetry in
                    await self?.handleTelemetry(sessionID: sessionID, telemetry: telemetry)
                },
                onMilestone: { [weak self] milestone in
                    await self?.handleTelemetryMilestone(milestone)
                },
                onModeChange: { [weak self] change in
                    await self?.handleTelemetryModeChange(change)
                }
            )
            otlpReceiver = receiver
            do {
                // Publish the port the bind actually landed on — possibly a
                // fallback candidate — as the one value every advertisement
                // (TmuxService env injection, PluginEnv endpoint, E2E
                // `/otlp-port`) reads. Left `nil` on total failure so those
                // consumers skip OTEL config instead of advertising a dead
                // (or foreign) endpoint.
                OTLPReceiver.advertisedPort = try await receiver.start()
            } catch {
                logger.error("Failed to start OTLP telemetry receiver: \(error)")
            }
        }

        /// Pushes the enabled plugins' OTLP namespace declarations (manifest
        /// `otlp` field, issue #617) to the receiver, replacing the previous
        /// table. Must run whenever the enabled-plugin set changes — startup
        /// enable, CLI enable/disable, URL/zip install, remove — so a declared
        /// namespace classifies exactly while its plugin is enabled. Resolved
        /// here once per change; the accumulator never queries the registry.
        ///
        /// Declarations are sorted by plugin id: the accumulator's table is
        /// first-write-wins, so a duplicate namespace resolves to the
        /// lexicographically-first plugin id on every launch (never Dictionary
        /// iteration order), and the loser is logged rather than silently
        /// swallowed.
        private func refreshOTLPPluginNamespaces() async {
            guard let registry = pluginRegistry, let receiver = otlpReceiver else { return }
            let declaring: [(id: String, otlp: PluginManifest.OTLP)] = registry.manifests
                .compactMap { id, manifest in
                    guard registry.isEnabled(id), let otlp = manifest.otlp else { return nil }
                    return (id: id, otlp: otlp)
                }
                .sorted { $0.id < $1.id }
            var namespaceOwners: [String: String] = [:]
            for (id, otlp) in declaring {
                let namespace = otlp.namespace.hasSuffix(".")
                    ? String(otlp.namespace.dropLast())
                    : otlp.namespace
                if let owner = namespaceOwners[namespace] {
                    logger.warning(
                        "Plugins '\(owner)' and '\(id)' both declare OTLP namespace '\(namespace)'; '\(owner)' wins"
                    )
                } else {
                    namespaceOwners[namespace] = id
                }
            }
            await receiver.updatePluginNamespaces(declaring.map(\.otlp))
        }

        /// Stamps accumulated telemetry onto the joined pane (the host sidebar
        /// updates synchronously), then throttles the cross-device push to at
        /// most once per second.
        private func handleTelemetry(sessionID: String, telemetry: SessionTelemetry) async {
            guard windowManager.applyTelemetry(telemetry, forClaudeSessionID: sessionID) != nil else {
                return // no pane bound to this session id yet
            }
            // Fold this snapshot into the durable per-project/day store (issue
            // #598) and refresh the host's own overview surfaces. Keyed by the
            // pane's detected project; skipped when none is known (can't attribute).
            if let usageStore, let projectPath = windowManager.detectedProjectPath(forClaudeSessionID: sessionID) {
                await usageStore.record(
                    projectPath: projectPath,
                    sessionID: sessionID,
                    telemetry: telemetry,
                    date: Date()
                )
                usageOverview = await currentUsageOverview()
            }
            guard let connectionManager = connectedViewerManager else { return }
            // Trailing throttle, not a debounce: if a push is already scheduled
            // this window, fold into it (it reads the latest pane state when it
            // fires). A debounce would cancel-and-reschedule on every event and
            // starve viewers during a sustained burst; this guarantees a flush
            // every ~1s while telemetry keeps arriving.
            guard pendingTelemetryPush == nil else { return }
            pendingTelemetryPush = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.pendingTelemetryPush = nil
                await connectionManager.pushSessionStateToAll()
            }
        }

        /// Turns a commit / PR milestone into exactly one notification per export
        /// tick, routed to the originating pane. Skipped when no pane is bound
        /// (the milestone can't be attributed to a visible session).
        private func handleTelemetryMilestone(_ milestone: TelemetryMilestone) async {
            guard let paneId = windowManager.paneId(forClaudeSessionID: milestone.sessionID) else { return }
            let project = windowManager.projectName(forClaudeSessionID: milestone.sessionID) ?? "your project"
            // Agent-aware copy (issue #602): milestone counters are Claude-only
            // today (`claude_code.commit.count` etc.), but resolve the owning
            // agent's name from its manifest so the notification stays correct if
            // a Codex commit/PR source ever lands. Uses `displayName`, not
            // `shortName`: the bundled short names are lowercase (issue #691) and
            // would read wrong mid-sentence ("claude committed…"). Falls back to
            // "Claude Code" when the pane's plugin id can't be resolved.
            let pluginID = windowManager.paneStates[paneId]?.agentSession?.pluginID
            let agent = pluginID.flatMap { pluginRegistry?.manifest($0)?.displayName } ?? "Claude Code"
            let spec = Self.milestoneNotification(milestone, agent: agent, project: project)
            await handlePluginNotification(spec, paneId: paneId)
        }

        /// Formats a milestone notification. The body adapts when more than one
        /// occurred within a single export window.
        private static func milestoneNotification(
            _ milestone: TelemetryMilestone,
            agent: String,
            project: String
        ) -> NotificationSpec {
            switch milestone.kind {
            case .commit:
                let title = "Committed"
                let body = milestone.count > 1
                    ? "\(agent) made \(milestone.count) commits in \(project)"
                    : "\(agent) committed in \(project)"
                return NotificationSpec(title: title, body: body, kind: .progress)
            case .pullRequest:
                let title = "Pull Request"
                let body = milestone.count > 1
                    ? "\(agent) opened \(milestone.count) pull requests in \(project)"
                    : "\(agent) opened a pull request in \(project)"
                return NotificationSpec(title: title, body: body, kind: .progress)
            }
        }

        /// Formats the one-shot end-of-session recap notification (issue #598).
        /// The body reuses the shared recap formatter so the push reads identically
        /// to the recap card.
        private static func recapNotification(_ recap: SessionRecap) -> NotificationSpec {
            let title = recap.projectName.map { "Done — \($0)" } ?? "Session complete"
            return NotificationSpec(title: title, body: recapDetailLine(recap), kind: .progress)
        }

        /// The current durable usage rollup, or `nil` when nothing has accrued yet
        /// (so a host with no usage doesn't push an empty overview or render an
        /// empty header). Recomputed from the store on demand.
        private func currentUsageOverview() async -> UsageOverview? {
            guard let usageStore else { return nil }
            let overview = await usageStore.overview(asOf: Date())
            return overview.isEmpty ? nil : overview
        }

        public func dashboardSnapshot() async throws -> DashboardSnapshot {
            try await dashboardSnapshot(forceRefresh: false)
        }

        package func dashboardSnapshot(forceRefresh: Bool) async throws -> DashboardSnapshot {
            guard let hostID = workspaceRecovery?.hostID else {
                throw ViewerRelayClientError.commandFailed("Host workspace identity is not ready.")
            }
            let sources = (pluginRegistry?.active ?? [:]).sorted { $0.key < $1.key }.map { id, core in
                HostDashboardService.Source(
                    id: id, name: pluginRegistry?.manifest(id)?.displayName ?? id,
                    reporter: core as? any AgentAccountReporting
                )
            }
            let usage = await usageStore?.overview(asOf: Date())
            let working = Set(windowManager.paneStates.values.compactMap { pane in
                pane.agentSession?.isWorking == true ? pane.agentSession?.paneId : nil
            }).count
            return await hostDashboard.snapshot(
                hostID: hostID, paths: tmuxService.panes.map(\.currentPath), sources: sources,
                usage: usage, workingAgentCount: working, forceRefresh: forceRefresh
            )
        }

        /// On session end (issue #598): fold the pane's final telemetry into the
        /// durable usage store, push a one-shot end-of-session recap, then evict the
        /// session's live state from both the store baselines and the OTLP receiver
        /// (#597). Reads the pane state before `endAgentSession` clears it. No-op
        /// when the pane never carried a Claude session id.
        private func finalizeEndedSession(paneId: String) async {
            // Snapshot everything needed off the pane *before* the first `await`:
            // `AppCoordinator` is `@MainActor`, so an interleaved event could mutate
            // (or clear) `paneStates[paneId]` across the actor hops below. Reading
            // immutable locals keeps the logic from silently picking up replaced state.
            guard let claudeSessionID = windowManager.paneStates[paneId]?.claudeSessionID else { return }
            let pane = windowManager.paneStates[paneId]
            let agentSession = pane?.agentSession
            let projectPath = agentSession?.detectedProjectPath
            let projectName = agentSession?.displayName
            let agentState = agentSession?.state
            if let telemetry = pane?.telemetry {
                if let usageStore {
                    if let projectPath, !projectPath.isEmpty {
                        await usageStore.record(
                            projectPath: projectPath,
                            sessionID: claudeSessionID,
                            telemetry: telemetry,
                            date: Date()
                        )
                        usageOverview = await currentUsageOverview()
                    }
                    // Always evict the baseline — even for a session that never
                    // resolved a project path (path arrived after `SessionEnd`, plain
                    // terminal, etc.) — so it can't leak toward `maxBaselines`.
                    await usageStore.evictSession(claudeSessionID)
                }
                if telemetry.tokensUsed > 0 {
                    var summary: String?
                    if case let .doneWorking(lastMessage) = agentState {
                        summary = lastMessage
                    }
                    let recap = SessionRecap(
                        telemetry: telemetry,
                        projectName: projectName,
                        summary: summary,
                        isFinal: true
                    )
                    await handlePluginNotification(Self.recapNotification(recap), paneId: paneId)
                }
            }
            await otlpReceiver?.evictSession(claudeSessionID)
        }

        /// Records a permission-mode change on the joined pane and pushes it (mode
        /// flips are rare, so this isn't throttled).
        private func handleTelemetryModeChange(_ change: TelemetryModeChange) async {
            let stamped = windowManager.applyPermissionMode(
                change.toMode,
                trigger: change.trigger,
                forClaudeSessionID: change.sessionID
            )
            guard stamped != nil else { return }
            await connectedViewerManager?.pushSessionStateToAll()
        }

        /// AppActionSink → drive the matching agent-blind Mac feature (spec §6).
        package func handlePluginAppAction(_ action: AppAction, event: PluginEvent, peer: PluginIngressPeer?, origin: PluginEventOrigin? = nil) async {
            guard currentPluginEventIsValid else { return }
            switch action {
            case let .openFileSuggestion(sessionID, path, displayName, isPlan, projectDir):
                // `sessionID` is the plugin's opaque session id; resolve it to a
                // tmux session name when it names a known pane, otherwise use it
                // verbatim (the markdown store keys purely by name).
                let sessionName = resolveSessionName(forPaneId: sessionID) ?? sessionID
                // Root the opened file tab at the project dir when the core knew
                // it (so the tree / relative-path header use the project root);
                // otherwise fall back to the file's immediate parent.
                let directoryPath = projectDir ?? URL(fileURLWithPath: path).deletingLastPathComponent().path
                markdownOpenSuggestionStore.suggest(MarkdownOpenSuggestion(
                    filePath: path,
                    directoryPath: directoryPath,
                    sessionName: sessionName,
                    isPlan: isPlan
                ))
                _ = displayName // label is derived from the path in the UI

            case let .dismissFileSuggestions(sessionID):
                // Mirrors the legacy `userPromptSubmit` path: start the 30s
                // auto-dismiss timer rather than clearing immediately, so the
                // suggestion lingers briefly after the user sends a new prompt.
                let sessionName = resolveSessionName(forPaneId: sessionID) ?? sessionID
                markdownOpenSuggestionStore.userSubmittedPrompt(sessionName: sessionName)

            case let .sessionEnded(sessionID, closePaneEligible):
                guard
                    let pane = windowManager.paneStates[sessionID],
                    let context = AgentSessionEndContext(event: event, pane: pane),
                    (peer != nil || origin.map { context.matches(origin: $0) } == true),
                    await acceptsSessionEnd(context, peer: peer) else { return }
                let workspacePane = pane.workspaceIdentity
                // `sessionID` carries the pane id in the plugin path. A session end
                // (any reason) resets the pane's session-scoped Mac state so a fresh
                // session doesn't inherit it.
                var sessionStateChanged = false
                // Snapshot the final recap and fold the session's last telemetry
                // into the durable store (issue #598), then evict its live state
                // from the store and the OTLP receiver (issue #597) — all before
                // `endAgentSession` clears the pane's join key and telemetry.
                await finalizeEndedSession(paneId: sessionID)
                if let endingPane = windowManager.paneStates[sessionID] {
                    observePaneForArchive(endingPane)
                    if
                        let paneUUID = endingPane.workspaceIdentity?.paneID,
                        archivedAgentTracker.trackedSession(forPane: paneUUID)?.descriptor == nil {
                        _ = await captureArchiveDescriptor(for: endingPane)
                    }
                }
                guard await acceptsSessionEnd(context, peer: peer) else { return }
                let shouldClosePane = tmuxService.shouldCloseAgentPane(after: context, eligible: closePaneEligible)
                // Yolo is per-pane app state the core never sees — clear it here.
                // Context compaction sends no SessionEnd, so yolo correctly survives
                // a compaction restart (issue #193).
                if windowManager.isYoloModeEnabled(for: sessionID) {
                    windowManager.setYoloMode(enabled: false, for: sessionID)
                    sessionStateChanged = true
                }
                // End only the binding validated above; no suspension between
                // validation and clearing pane-local state.
                let endedAgentID = agentID(forPane: sessionID)
                agentModelCatalogs.removeValue(forKey: sessionID)
                if windowManager.endAgentSession(forPane: sessionID) {
                    sessionStateChanged = true
                }
                await clearWorkflowApprovalNotificationsIfNeeded(forPane: sessionID, agentID: endedAgentID)
                if sessionStateChanged {
                    await connectedViewerManager?.pushSessionStateToAll()
                }
                // A session that was needing attention when it ended lowers the
                // pending count without any notification — clear the iOS badge.
                await broadcastBadgeDecreaseIfNeeded()
                // Close the pane when the core signals eligibility (the core folds
                // in both the clean-exit check and the per-agent pref).
                guard shouldClosePane, let workspacePane else { return }
                // The SessionEnd hook fires while the agent is still mid-exit, so
                // killing the pane now would truncate its final output. Mirror the
                // legacy `closePaneWhenClaudeExits`: poll until the agent process
                // has left the pane (up to 30s), then a 1s grace, before killing.
                // Detached so the sink returns immediately.
                let processNames = pluginRegistry?.processNamesByPlugin ?? [:]
                Task { [weak self, tmuxService] in
                    for _ in 0..<30 {
                        try? await Task.sleep(for: .seconds(1))
                        guard let self, windowManager.paneStates[sessionID]?.agentSession == nil else { return }
                        guard let panes = await tmuxService.detectAgentPanesIfAvailable(processNamesByPlugin: processNames, refreshSnapshot: true) else { return }
                        if panes[sessionID] == nil {
                            try? await Task.sleep(for: .seconds(1))
                            guard
                                let latest = await tmuxService.detectAgentPanesIfAvailable(processNamesByPlugin: processNames, refreshSnapshot: true),
                                latest[sessionID] == nil, windowManager.paneStates[sessionID]?.agentSession == nil else { return }
                            try? await tmuxService.killPane(sessionID, expectedWorkspacePane: workspacePane)
                            return
                        }
                    }
                }
            }
        }

        // MARK: - Plugin Runtime Host Send Sinks

        @discardableResult
        package func deliverPluginResponse(
            pluginID: String,
            sessionID: String,
            requestID: String,
            response: AgentResponse,
            expectedWorkspacePane: WorkspacePaneIdentity? = nil,
            requiresOpenForm: Bool = true,
            automatic: Bool = false
        ) async -> Bool {
            do {
                try await deliverVerifiedPluginResponse(
                    pluginID: pluginID,
                    sessionID: sessionID,
                    requestID: requestID,
                    response: response,
                    expectedWorkspacePane: expectedWorkspacePane,
                    requiresOpenForm: requiresOpenForm,
                    automatic: automatic
                )
                return true
            } catch {
                logger.info("Dropping or rejecting Agent response: \(error)")
                return false
            }
        }

        package func deliverVerifiedPluginResponse(
            pluginID: String,
            sessionID: String,
            requestID: String,
            response: AgentResponse,
            expectedWorkspacePane: WorkspacePaneIdentity? = nil,
            requiresOpenForm: Bool = true,
            automatic: Bool = false
        ) async throws {
            guard currentPluginEventIsValid, let core = pluginRegistry?.core(pluginID), let pane = windowManager.paneStates[sessionID] else {
                throw PluginResponseContext.Failure.changed
            }
            let blocking: Bool = switch response {
            case .prompt,
                 .replyAfterStop: false
            default: requiresOpenForm
            }
            let context = try PluginResponseContext(pluginID: pluginID, pane: pane, requestID: blocking ? requestID : nil, expectedWorkspacePane: expectedWorkspacePane, requiresYolo: automatic)
            try await PluginResponseContext.$current.withValue(context) {
                if automatic, let native = core as? any PluginAutomaticPermissionDelivery {
                    let delivered = await native.autoApprovePermission(sessionID: sessionID, requestID: requestID)
                    guard delivered && self.currentPluginEventIsValid && self.windowManager.isYoloModeEnabled(for: sessionID) else {
                        throw PluginResponseContext.Failure.changed
                    }
                    return
                }
                if let verified = core as? any PluginVerifiedResponseDelivery {
                    try await verified.deliverVerifiedResponse(sessionID: sessionID, requestID: requestID, response)
                } else {
                    await core.deliverResponse(sessionID: sessionID, requestID: requestID, response)
                }
                if !automatic {
                    self.recordRoomUserInteraction(paneID: sessionID)
                }
            }
        }

        private func pluginInputIdentity(pluginID: String, sessionID: String, captured: PluginResponseContext? = nil) throws -> WorkspacePaneIdentity? {
            guard let pane = windowManager.paneStates[sessionID] else { throw PluginResponseContext.Failure.changed }
            let context = try captured ?? PluginResponseContext.current ?? PluginResponseContext(pluginID: pluginID, pane: pane, requestID: nil)
            try context.validate(pluginID: pluginID, paneID: sessionID, pane: pane)
            guard !context.requiresYolo || windowManager.isYoloModeEnabled(for: sessionID) else { throw PluginResponseContext.Failure.changed }
            guard
                currentPluginEventIsValid,
                let live = windowManager.currentAgentBinding(forPane: sessionID),
                live.pluginID == pluginID, live.runtimeID == context.processRuntimeID else { throw PluginResponseContext.Failure.changed }
            return context.workspaceIdentity
        }

        /// SendTextSink → write verbatim text to the pane backing the session.
        private func handlePluginSendText(pluginID: String, sessionID: String, text: String) async {
            guard !text.isEmpty else { return }
            do {
                guard let pane = windowManager.paneStates[sessionID] else { throw PluginResponseContext.Failure.changed }
                let context = try PluginResponseContext.current ?? PluginResponseContext(pluginID: pluginID, pane: pane, requestID: nil)
                let identity = try pluginInputIdentity(pluginID: pluginID, sessionID: sessionID, captured: context)
                try await tmuxService.sendKeys(sessionID, keys: text, literal: true, expectedWorkspacePane: identity) { [self] launch in
                    _ = try pluginInputIdentity(pluginID: pluginID, sessionID: sessionID, captured: context)
                    try launch()
                }
            } catch {
                logger.warning("Plugin sendText failed for \(sessionID): \(error)")
            }
        }

        /// SendKeysSink → send a key sequence to the pane backing the session.
        /// Reuses the shared `TmuxKey` vocabulary (`PluginTmuxKey` is its alias)
        /// and the batching `send-keys` path (`TmuxService.sendKeystrokes`).
        package func handlePluginSendKeys(pluginID: String, sessionID: String, keys: [PluginTmuxKey]) async -> PluginKeyDeliveryResult {
            guard !keys.isEmpty else { return .notWritten }
            let launches = OSAllocatedUnfairLock(initialState: 0)
            do {
                guard let pane = windowManager.paneStates[sessionID] else { throw PluginResponseContext.Failure.changed }
                let context = try PluginResponseContext.current ?? PluginResponseContext(pluginID: pluginID, pane: pane, requestID: nil)
                let identity = try pluginInputIdentity(pluginID: pluginID, sessionID: sessionID, captured: context)
                try await tmuxService.sendKeystrokes(sessionID, keys: keys, expectedWorkspacePane: identity) { [self] launch in
                    _ = try pluginInputIdentity(pluginID: pluginID, sessionID: sessionID, captured: context)
                    try launch()
                    launches.withLock { $0 += 1 }
                }
                return .delivered
            } catch {
                logger.warning("Plugin sendKeys failed for \(sessionID): \(error)")
                let count = launches.withLock { $0 }
                if count == 0 {
                    return .notWritten
                }
                if count == 1, case let TmuxError.commandFailed(message) = error, message == WorkspaceTerminalInputGuard.rejectionMessage {
                    return .notWritten
                }
                return .uncertain
            }
        }

        /// SetProjectsSink → store the plugin's project list and push the merged
        /// set to viewers via the existing `SessionStateMessage.agentProjects`
        /// payload (spec §7.2).
        private func handlePluginSetProjects(pluginID: String, projects: [AgentProject]) async {
            #if DEBUG
                // E2E: once a deterministic project set is seeded, it is authoritative —
                // ignore the cores' real `~/.claude.json` / `~/.codex` scans so the
                // project-list / sidebar / new-session screenshots stay stable.
                guard !e2eSeededProjects else { return }
            #endif
            pluginProjects[pluginID] = projects
            await connectedViewerManager?.pushSessionStateToAll()
        }

        /// The merged per-plugin project list for the iOS session-state push.
        /// Read by `ConnectedViewerManager` when building `SessionStateMessage`.
        public func currentAgentProjects() -> [AgentProject] {
            mergedPluginProjects()
        }

        /// Validate the local Host directory and resolve the owning plugin's
        /// launch, using the same preparation as incoming Viewer requests.
        /// Explicit agent requests cannot silently fall back to a shell.
        package func resolveLaunch(
            forPluginID pluginID: String,
            projectPath: String,
            requireAgentLaunch: Bool = false,
            worktree: ForkAgentSession.Worktree? = nil,
            providerID: String? = nil
        ) async throws -> RoomLaunchPreparation {
            try await RoomLaunchPreparation.prepare(
                path: projectPath,
                pluginID: pluginID,
                requireAgentLaunch: requireAgentLaunch,
                core: pluginRegistry?.core(pluginID),
                worktree: worktree,
                providerID: providerID
            )
        }

        // MARK: - Private Setup Methods

        package nonisolated static func parseCLISessionState(_ state: String) throws -> CLIRoomState? {
            guard let parsed = CLIRoomState.parse(state) else {
                throw APIError.notFound(
                    "Unknown state '\(state)'. Use working, idle, waiting, or clear."
                )
            }
            return switch parsed {
            case let .set(value): value
            case .clear: nil
            }
        }

        package static func applyCLISessionState(
            _ override: CLIRoomState?,
            paneId: String?,
            sessionId: String?,
            refreshedPanes: [PaneInfo],
            currentPanes: [PaneInfo],
            windowManager: MirrorWindowManager
        ) -> Int {
            windowManager.batchingDerivedSync {
                // Reconcile the current snapshot, never an older result held across an actor hop.
                windowManager.updatePaneStates(from: currentPanes)

                let targets: [String]
                if let paneId {
                    targets = refreshedPanes.contains(where: { $0.paneId == paneId }) ? [paneId] : []
                } else if let sessionId {
                    targets = refreshedPanes.filter { $0.sessionName == sessionId }.map(\.paneId)
                } else {
                    let active = refreshedPanes.first(where: { $0.isActive && $0.isWindowActive })
                    targets = active.map { [$0.paneId] } ?? []
                }
                let refreshedIdentities = Dictionary(
                    refreshedPanes.map { ($0.paneId, $0.workspaceIdentity) },
                    uniquingKeysWith: { first, _ in first }
                )
                let currentIdentities = Dictionary(
                    currentPanes.map { ($0.paneId, $0.workspaceIdentity) },
                    uniquingKeysWith: { first, _ in first }
                )
                let validatedTargets = targets.filter { target in
                    guard let original = refreshedIdentities[target] ?? nil else { return false }
                    return (currentIdentities[target] ?? nil) == original
                }
                return windowManager.setCLISessionState(override, forPanes: validatedTargets)
            }
        }

        /// Resolves the session a `set_title` / `set_color` request should
        /// target. Window/pane targeting is intentionally unsupported — the
        /// CLI flags only expose `--session`, and `paneId` (when present) is
        /// just used to look up the calling pane's session.
        package static func resolveSessionTarget(
            sessionId: String?,
            paneId: String?,
            tmux: TmuxService,
            method: String,
            allowUnattached: Bool = false
        ) async throws -> (info: PaneInfo, identity: WorkspacePaneIdentity) {
            if let sessionId {
                return try await tmux.captureWorkspacePane(target: TmuxService.sessionTarget(sessionId))
            }
            if let paneId {
                return try await tmux.captureWorkspacePane(target: paneId)
            }
            let panes = await tmux.refreshPanes()
            let attached = tmux.attachedSessionNames
            guard let pane = panes.first(where: { attached.contains($0.sessionName) }) ?? (allowUnattached ? panes.first : nil) else {
                throw APIError.notFound("No resolvable session target for \(method)")
            }
            return try await tmux.captureWorkspacePane(target: pane.paneId, expectedServerID: pane.tmuxServerID)
        }

        package static func resolvePaneTarget(_ paneId: String?, tmux: TmuxService) async throws -> (info: PaneInfo, identity: WorkspacePaneIdentity) {
            if let paneId {
                return try await tmux.captureWorkspacePane(target: paneId)
            }
            let panes = await tmux.refreshPanes()
            guard let pane = panes.first(where: { $0.isActive && $0.isWindowActive }) else {
                throw APIError.notFound("No matching pane found")
            }
            return try await tmux.captureWorkspacePane(target: pane.paneId, expectedServerID: pane.tmuxServerID)
        }

        package nonisolated static func sendCLIInput(_ paneID: String?, tmux: TmuxService, text: String? = nil, key: String? = nil) async throws {
            let receivedAt = AgentWorkflowInputGate.receivedAt ?? .now
            // An explicit pane can veto exit even while the main actor is busy.
            // Aliases and implicit targets still carry the original receipt through lookup.
            if
                let paneID, paneID.first == "%", UInt64(paneID.dropFirst()) != nil,
                text?.isEmpty == false || key != nil,
                tmux.workflowInputGate?.admitEdit(paneID: paneID, receivedAt: receivedAt) == false {
                throw AgentWorkflowInputGate.rejectedInput
            }
            try await AgentWorkflowInputGate.$receivedAt.withValue(receivedAt) {
                let target = try await resolvePaneTarget(paneID, tmux: tmux)
                if let text, !text.isEmpty {
                    try await tmux.sendKeys(target.info.paneId, keys: text, literal: true, expectedWorkspacePane: target.identity)
                }
                if let key {
                    try await tmux.sendKeys(target.info.paneId, keys: key, expectedWorkspacePane: target.identity)
                }
            }
        }

        /// Builds the live CLI API request router wired to this coordinator's services.
        package func makeAPIRouter() -> LiveAPIRequestRouter {
            let tmux = tmuxService
            let winManager = windowManager
            let editorManager = editorSessionManager
            let notificationService = terminalNotificationService
            return LiveAPIRequestRouter(
                onSessionList: { [tmux, winManager] in
                    await MainActor.run {
                        let panes = tmux.panes
                        let attached = tmux.attachedSessionNames
                        let allWindows = LocalTmuxWindow.groupPanes(panes)
                        let grouped = LocalRoom.groupWindows(allWindows, resources: tmux.resourceRooms)
                        return grouped.map { session in
                            let pinned = session.isPinned(paneStates: winManager.paneStates)
                            let interaction = session.lastUserInteractionAt(paneStates: winManager.paneStates)
                            return APISessionInfo(
                                id: session.sessionName,
                                name: session.sessionName,
                                windowCount: session.windows.count,
                                isAttached: attached.contains(session.sessionName),
                                isPinned: pinned,
                                lastUserInteractionAt: interaction.map { Int($0.timeIntervalSince1970) }
                            ).toJSONValue()
                        }
                    }
                },
                onSessionCreate: { [weak self, tmux, winManager] name, path, title, color, ifMissing in
                    guard let self else { throw APIError.notFound("Host is shutting down.") }
                    let baseName = name ?? "main"
                    let canonicalName = TmuxService.sanitizedSessionBaseName(baseName)
                    let canonicalRequested = name.map(TmuxService.sanitizedSessionBaseName)
                    return try await self.roomCreationGate.withLock(canonicalSessionName: canonicalName) {
                        // Honor `if_missing` using the exact sanitized tmux name (R08, R63).
                        if
                            ifMissing, let canonical = canonicalRequested,
                            await tmux.sessionExists(named: canonical) {
                            let panes = await tmux.refreshPanes()
                            let attached = await MainActor.run { tmux.attachedSessionNames }
                            let windowCount = LocalTmuxWindow.groupPanes(panes)
                                .filter { $0.sessionName == canonical }.count
                            return LiveAPIRequestRouter.RoomCreateResult(
                                info: APISessionInfo(
                                    id: canonical,
                                    name: canonical,
                                    windowCount: max(windowCount, 1),
                                    isAttached: attached.contains(canonical)
                                ).toJSONValue(),
                                created: false
                            )
                        }
                        let workingDirectory = path ?? FileManager.default.homeDirectoryForCurrentUser.path
                        let created = try await tmux.createSession(
                            baseName: baseName,
                            width: 200,
                            height: 50,
                            workingDirectory: workingDirectory,
                            reuseIfExists: ifMissing
                        )
                        let sessionName = created.sessionName
                        if !created.created {
                            let panes = await tmux.refreshPanes()
                            let attached = await MainActor.run { tmux.attachedSessionNames }
                            let windowCount = LocalTmuxWindow.groupPanes(panes)
                                .filter { $0.sessionName == sessionName }.count
                            return LiveAPIRequestRouter.RoomCreateResult(
                                info: APISessionInfo(
                                    id: sessionName,
                                    name: sessionName,
                                    windowCount: max(windowCount, 1),
                                    isAttached: attached.contains(sessionName)
                                ).toJSONValue(),
                                created: false
                            )
                        }
                        let target = try await tmux.captureWorkspacePane(target: created.paneId, expectedServerID: created.serverID)
                        if let title {
                            try await winManager.setSessionDescription(title, for: sessionName, expectedWorkspacePane: target.identity)
                        }
                        if let color {
                            try await winManager.setSessionColor(color, for: sessionName, expectedWorkspacePane: target.identity)
                        }
                        await MainActor.run { [weak self] in
                            self?.recordRoomUserInteraction(paneID: created.paneId, sessionName: sessionName, sessionID: target.identity.sessionID)
                        }
                        return LiveAPIRequestRouter.RoomCreateResult(
                            info: APISessionInfo(
                                id: sessionName,
                                name: sessionName,
                                windowCount: 1,
                                isAttached: false
                            ).toJSONValue(),
                            created: true
                        )
                    }
                },
                onSessionCreateExtended: { [weak self, tmux, winManager] params in
                    guard let self else { throw APIError.notFound("Host is shutting down.") }
                    let outcome = try await Self.createLocalSessionExtended(
                        params: params,
                        tmux: tmux,
                        gate: self.roomCreationGate,
                        coreForPlugin: { [weak self] pluginID in
                            self?.pluginRegistry?.core(pluginID)
                        }
                    )
                    let sessionName = outcome.sessionName
                    if !outcome.created {
                        let panes = await tmux.refreshPanes()
                        let attached = await MainActor.run { tmux.attachedSessionNames }
                        let windowCount = LocalTmuxWindow.groupPanes(panes)
                            .filter { $0.sessionName == sessionName }.count
                        return LiveAPIRequestRouter.RoomCreateResult(
                            info: APISessionInfo(
                                id: sessionName,
                                name: sessionName,
                                windowCount: max(windowCount, 1),
                                isAttached: attached.contains(sessionName)
                            ).toJSONValue(),
                            created: false
                        )
                    }
                    let target = try await tmux.captureWorkspacePane(target: outcome.paneId, expectedServerID: outcome.serverID)
                    if let title = params["title"]?.stringValue {
                        try await winManager.setSessionDescription(title, for: sessionName, expectedWorkspacePane: target.identity)
                    }
                    if let rawColor = params["color"]?.stringValue, !rawColor.isEmpty, let color = RoomColor.parse(rawColor) {
                        try await winManager.setSessionColor(color, for: sessionName, expectedWorkspacePane: target.identity)
                    }
                    if let emoji = params["emoji"]?.stringValue, !emoji.isEmpty {
                        try await winManager.setSessionEmoji(emoji, for: sessionName, expectedWorkspacePane: target.identity)
                    }
                    if let pinned = params["pinned"]?.boolValue {
                        try await self.setCLISessionPinned(pinned, sessionId: sessionName, paneId: outcome.paneId)
                    }
                    await MainActor.run { [weak self] in
                        self?.recordRoomUserInteraction(paneID: outcome.paneId, sessionName: sessionName, sessionID: target.identity.sessionID)
                    }
                    return LiveAPIRequestRouter.RoomCreateResult(
                        info: APISessionInfo(
                            id: sessionName,
                            name: sessionName,
                            windowCount: 1,
                            isAttached: false
                        ).toJSONValue(),
                        created: true
                    )
                },
                onSessionSelect: { [tmux, weak self] sessionId in
                    // Point tmux's current window at the session. This also
                    // validates the id — a bad session throws and surfaces as a
                    // CLI error. `=` forces exact session-name matching;
                    // without it tmux prefix-matches, so a nonexistent
                    // "foo" would silently resolve to a session named
                    // "foo-bar". Trailing `:` resolves to the session's
                    // current window; `:!` would fail with "can't find
                    // window: !" on sessions without prior window-switch
                    // history.
                    let target = try await tmux.captureWorkspacePane(target: TmuxService.sessionTarget(sessionId))
                    try await tmux.selectSession(sessionId, expectedWorkspacePane: target.identity)
                    await MainActor.run { [weak self] in
                        self?.recordRoomUserInteraction(sessionName: sessionId, sessionID: target.identity.sessionID)
                    }
                    // Drive the app's sidebar/detail selection so the UI
                    // actually switches to the requested session. `select-window`
                    // alone only moves tmux's active window *within* a session;
                    // MainView's follow-active-window logic is scoped to the
                    // already-selected session and never crosses to a different
                    // one, so without this the app stays on the old session.
                    await self?.revealLocalRoom(sessionId, identity: target.identity)
                },
                onSessionCurrent: { [tmux] in
                    await MainActor.run {
                        let panes = tmux.panes
                        let attached = tmux.attachedSessionNames
                        guard
                            let firstAttached = panes.first(where: {
                                attached.contains($0.sessionName)
                            }) else { return nil }
                        let allWindows = LocalTmuxWindow.groupPanes(panes)
                        let windowCount = allWindows.filter { $0.sessionName == firstAttached.sessionName }.count
                        return APISessionInfo(
                            id: firstAttached.sessionName,
                            name: firstAttached.sessionName,
                            windowCount: windowCount,
                            isAttached: true
                        ).toJSONValue()
                    }
                },
                onSessionClose: { [tmux] sessionId in
                    try await tmux.killSession(sessionId)
                },
                onSessionSetState: { [tmux, winManager, weak self] state, paneId, sessionId in
                    let override = try Self.parseCLISessionState(state)
                    let panes = await tmux.refreshPanes()
                    return await MainActor.run { () -> Int in
                        let applied = Self.applyCLISessionState(
                            override,
                            paneId: paneId,
                            sessionId: sessionId,
                            refreshedPanes: panes,
                            currentPanes: tmux.panes,
                            windowManager: winManager
                        )
                        if applied > 0 {
                            Task {
                                await self?.connectedViewerManager?.pushSessionStateToAll()
                                await self?.broadcastBadgeDecreaseIfNeeded()
                            }
                        }
                        return applied
                    }
                },
                onSessionSetTitle: { [tmux, winManager] title, sessionId, paneId in
                    // Always applies at session scope. `paneId` (typically
                    // forwarded from $TMUX_PANE) is used solely to look up the
                    // session that pane belongs to; the option is then written
                    // on that session.
                    let resolvedSession = try await Self.resolveSessionTarget(
                        sessionId: sessionId,
                        paneId: paneId,
                        tmux: tmux,
                        method: "session.set_title"
                    )
                    try await winManager.setSessionDescription(title, for: resolvedSession.info.sessionName, expectedWorkspacePane: resolvedSession.identity)
                },
                onSessionSetColor: { [tmux, winManager] color, sessionId, paneId in
                    let resolvedSession = try await Self.resolveSessionTarget(
                        sessionId: sessionId,
                        paneId: paneId,
                        tmux: tmux,
                        method: "session.set_color"
                    )
                    try await winManager.setSessionColor(color, for: resolvedSession.info.sessionName, expectedWorkspacePane: resolvedSession.identity)
                },
                onSessionSetEmoji: { [tmux, winManager] emoji, sessionId, paneId in
                    let resolvedSession = try await Self.resolveSessionTarget(
                        sessionId: sessionId,
                        paneId: paneId,
                        tmux: tmux,
                        method: "session.set_emoji"
                    )
                    try await winManager.setSessionEmoji(emoji, for: resolvedSession.info.sessionName, expectedWorkspacePane: resolvedSession.identity)
                },
                onSessionSetPinned: { [weak self] pinned, sessionId, paneId in
                    guard let self else { throw AgentWorkflowError("Host unavailable.") }
                    try await self.setCLISessionPinned(pinned, sessionId: sessionId, paneId: paneId)
                },
                onWindowList: { [tmux] sessionId, paneId in
                    let panes = await tmux.refreshPanes()
                    let allWindows = LocalTmuxWindow.groupPanes(panes)
                    let resolvedSessionId = sessionId
                        ?? paneId.flatMap { id in panes.first(where: { $0.paneId == id })?.sessionName }
                    let filtered = if let resolvedSessionId {
                        allWindows.filter { $0.sessionName == resolvedSessionId }
                    } else {
                        allWindows
                    }
                    return filtered.map { window in
                        APIWindowInfo(
                            id: window.id,
                            index: window.windowIndex,
                            name: window.windowName,
                            paneCount: window.panes.count,
                            isActive: window.isWindowActive,
                            sessionId: window.sessionName
                        ).toJSONValue()
                    }
                },
                onWindowCreate: { [tmux] sessionId, path, paneId, name in
                    let target = try await Self.resolveSessionTarget(sessionId: sessionId, paneId: paneId, tmux: tmux, method: "window.create", allowUnattached: true)
                    let spec = CreateTmuxWindow(
                        sessionName: target.info.sessionName,
                        workingDirectory: path,
                        windowName: name
                    )
                    let result = try await TmuxWindowCreation.createWithResolvedProvider(
                        spec,
                        core: nil,
                        tmux: tmux,
                        expectedWorkspacePane: target.identity,
                        windowName: name
                    )
                    let created = try await tmux.captureWorkspacePane(
                        target: result.paneID,
                        expectedServerID: result.serverID ?? target.identity.serverID
                    )
                    if result.routedToDirectorySession {
                        guard created.info.sessionName == result.sessionName else {
                            throw APIError.notFound("The new window changed before it could be returned")
                        }
                    } else {
                        guard created.identity.sessionID == target.identity.sessionID else {
                            throw APIError.notFound("The new window changed before it could be returned")
                        }
                    }
                    let newPane = created.info
                    return APIWindowInfo(
                        id: newPane.windowId,
                        index: newPane.windowIndex,
                        name: newPane.windowName,
                        paneCount: 1,
                        isActive: true,
                        sessionId: newPane.sessionName
                    ).toJSONValue()
                },
                onWindowCreateExtended: { [weak self, tmux] params in
                    guard let self else { throw APIError.notFound("Host is shutting down.") }
                    let sessionId = params["session_id"]?.stringValue
                    let paneId = params["pane_id"]?.stringValue
                    let path = params["path"]?.stringValue
                    let name = params["name"]?.stringValue
                    let pluginID = params["plugin_id"]?.stringValue
                    let providerID = params["provider_id"]?.stringValue
                    let resourceSessionID = params["resource_session_id"]?.stringValue.flatMap(UUID.init(uuidString:))
                    let specDraft = CreateTmuxWindow(
                        sessionName: sessionId ?? "",
                        workingDirectory: path,
                        pluginID: pluginID,
                        providerID: providerID,
                        resourceSessionID: resourceSessionID,
                        windowName: name
                    )
                    let core: (any PluginCore)? = if let effectivePlugin = TmuxWindowCreation.effectiveLaunchPluginID(for: specDraft) {
                        await self.pluginRegistry?.core(effectivePlugin)
                    } else {
                        nil
                    }
                    let targetSessionName: String
                    let expectedWorkspacePane: WorkspacePaneIdentity?
                    let expectedSessionID: UUID
                    let expectedServerID: String?
                    if let resourceSessionID {
                        guard let requestedRoom = sessionId, !requestedRoom.isEmpty else {
                            throw APIError.invalidParams("room is required when resource_session_id is provided.")
                        }
                        if let existing = try? await tmux.captureWorkspacePane(target: TmuxService.sessionTarget(requestedRoom)) {
                            guard existing.identity.sessionID == resourceSessionID else {
                                throw APIError.notFound("The room changed. Select it again.")
                            }
                            targetSessionName = existing.info.sessionName
                            expectedWorkspacePane = existing.identity
                            expectedSessionID = existing.identity.sessionID
                            expectedServerID = existing.identity.serverID
                        } else {
                            let hasResourceRoom = await MainActor.run {
                                tmux.resourceRooms.contains { $0.id == resourceSessionID && $0.name == requestedRoom }
                            }
                            guard hasResourceRoom else {
                                throw APIError.notFound("Resource room '\(requestedRoom)' (\(resourceSessionID.uuidString)) not found.")
                            }
                            targetSessionName = requestedRoom
                            expectedWorkspacePane = nil
                            expectedSessionID = resourceSessionID
                            expectedServerID = nil
                        }
                    } else {
                        let target = try await Self.resolveSessionTarget(sessionId: sessionId, paneId: paneId, tmux: tmux, method: "window.create", allowUnattached: true)
                        targetSessionName = target.info.sessionName
                        expectedWorkspacePane = target.identity
                        expectedSessionID = target.identity.sessionID
                        expectedServerID = target.identity.serverID
                    }
                    let spec = CreateTmuxWindow(
                        sessionName: targetSessionName,
                        workingDirectory: path,
                        pluginID: pluginID,
                        providerID: providerID,
                        resourceSessionID: resourceSessionID
                    )
                    let result = try await TmuxWindowCreation.createWithResolvedProvider(
                        spec,
                        core: core,
                        tmux: tmux,
                        expectedWorkspacePane: expectedWorkspacePane,
                        windowName: name
                    )
                    let created = try await tmux.captureWorkspacePane(
                        target: result.paneID,
                        expectedServerID: result.serverID ?? expectedServerID
                    )
                    if result.routedToDirectorySession {
                        guard created.info.sessionName == result.sessionName else {
                            throw APIError.notFound("The new window changed before it could be returned")
                        }
                    } else {
                        guard created.identity.sessionID == expectedSessionID else {
                            throw APIError.notFound("The new window changed before it could be returned")
                        }
                    }
                    let newPane = created.info
                    return APIWindowInfo(
                        id: newPane.windowId,
                        index: newPane.windowIndex,
                        name: newPane.windowName,
                        paneCount: 1,
                        isActive: true,
                        sessionId: newPane.sessionName
                    ).toJSONValue()
                },
                onWindowSelect: { [tmux] windowId in
                    let target = try await tmux.captureWorkspacePane(target: windowId)
                    try await tmux.selectWindow(windowId, expectedWorkspacePane: target.identity)
                },
                onWindowClose: { [tmux] windowId in
                    try await tmux.killWindow(windowId)
                },
                onWindowSetName: { [weak self] windowId, name in
                    guard let self else { throw AgentWorkflowError("Host unavailable.") }
                    try await self.renameCLIWindow(windowId, name: name)
                },
                onWindowSetNameControl: { [weak self, tmux] windowId, name, syncAgent, expectedConversation, expectedRuntime in
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        throw APIError.invalidParams("name cannot be empty")
                    }
                    guard let self else {
                        throw APIError.notFound("Host is shutting down.")
                    }
                    let target = try await tmux.captureWorkspacePane(target: windowId)
                    var expectedAgentTarget: AgentSessionControlTarget?
                    if syncAgent {
                        await self.refreshAgentCommandIdentity()
                        let live = await MainActor.run { self.windowManager.liveAgentControlTarget(forPane: target.info.paneId) }
                        if let expectedConversation, !expectedConversation.isEmpty {
                            let fallbackPlugin = await MainActor.run { self.windowManager.paneStates[target.info.paneId]?.agentSession?.pluginID }
                            let pluginID = live?.pluginID ?? fallbackPlugin
                            let runtimeID = (expectedRuntime?.isEmpty == false ? expectedRuntime : nil) ?? live?.runtimeID
                            if let pluginID, let runtimeID {
                                expectedAgentTarget = AgentSessionControlTarget(
                                    workspacePane: target.identity,
                                    pluginID: pluginID,
                                    runtimeID: runtimeID,
                                    conversationID: expectedConversation
                                )
                            }
                        } else if let expectedRuntime, !expectedRuntime.isEmpty {
                            if let live {
                                expectedAgentTarget = AgentSessionControlTarget(
                                    workspacePane: target.identity,
                                    pluginID: live.pluginID,
                                    runtimeID: expectedRuntime,
                                    conversationID: live.conversationID
                                )
                            }
                        } else {
                            expectedAgentTarget = live
                        }
                    }
                    let feedback = try await self.renameTerminalWindow(
                        windowId,
                        name: trimmed,
                        expectedWorkspacePane: target.identity,
                        expectedAgentTarget: expectedAgentTarget
                    )
                    var response: [String: JSONValue] = [
                        "ok": .bool(true),
                        "renamed": .bool(true),
                    ]
                    if let feedback {
                        response["agent_sync"] = .object(AgentControlCLIService.encodeRenameFeedback(feedback))
                    } else if syncAgent {
                        response["agent_sync"] = .object([
                            "outcome": .string(AgentSessionRenameFeedback.Outcome.notSent.rawValue),
                            "message": .string("Tab renamed. No verified Agent conversation was found in this window."),
                            "can_retry": .bool(false),
                        ])
                    }
                    return response
                },
                onPaneList: { [weak self, tmux, winManager] windowId, paneId in
                    let panes = await tmux.refreshPanes()
                    return await MainActor.run {
                        let resolvedWindowId = windowId
                            ?? paneId.flatMap { id in panes.first(where: { $0.paneId == id })?.windowId }
                        let filtered = if let resolvedWindowId {
                            panes.filter { $0.windowId == resolvedWindowId }
                        } else {
                            panes
                        }
                        return filtered.map { pane in
                            if let self {
                                return self.makeAPIPaneInfo(pane: pane).toJSONValue()
                            }
                            let hasSession = winManager.paneStates[pane.paneId]?.agentSession != nil
                            return APIPaneInfo(
                                id: pane.paneId,
                                index: pane.paneIndex,
                                isActive: pane.isActive,
                                command: pane.command,
                                cwd: pane.currentPath,
                                width: pane.width,
                                height: pane.height,
                                windowId: pane.windowId,
                                hasAgentSession: hasSession
                            ).toJSONValue()
                        }
                    }
                },
                onPaneSplit: { [tmux, winManager] paneId, direction, path, shellCommand in
                    let horizontal = direction == "right" || direction == "horizontal"
                    let target = try await Self.resolvePaneTarget(paneId, tmux: tmux)
                    let workingDirectory = path ?? FileManager.default.homeDirectoryForCurrentUser.path
                    let newPaneId = try await tmux.splitPane(
                        target.info.paneId,
                        horizontal: horizontal,
                        workingDirectory: workingDirectory,
                        shellCommand: shellCommand,
                        expectedWorkspacePane: target.identity
                    )
                    // `refreshPanes()` early-returns the stale cached list when a
                    // periodic refresh is already in flight, so the freshly-split
                    // pane can be missing on the first try (more likely on a slow
                    // machine). The pane definitely exists — `split-window` just
                    // returned its id — so retry the refresh until it shows up.
                    var newPane: PaneInfo?
                    for attempt in 0..<PaneSurfaceRetry.attempts {
                        newPane = nil
                        let panes = await tmux.refreshPanes()
                        await MainActor.run { _ = winManager.updatePaneStates(from: tmux.panes) }
                        if
                            let found = panes.first(where: { $0.paneId == newPaneId }),
                            found.tmuxServerID == target.identity.serverID,
                            found.workspaceIdentity?.sessionID == target.identity.sessionID,
                            found.workspaceIdentity?.windowID == target.identity.windowID {
                            // Keep the latest snapshot even if it's still settling,
                            // so we return the pane rather than throwing if the cwd
                            // never resolves.
                            newPane = found
                            // The pane can surface mid-spawn: while its
                            // `default-command` wrapper is still running the
                            // `printf` OSC-color preamble before `exec zsh`, tmux
                            // reports `pane_current_command=printf` and an empty
                            // `pane_current_path`. Poll on until the shell settles
                            // so the returned JSON carries the real cwd (e.g. the
                            // `--path` the caller asked for), not a spawn-time blank.
                            if !found.currentPath.isEmpty {
                                break
                            }
                        }
                        if attempt < PaneSurfaceRetry.attempts - 1 {
                            try await Task.sleep(for: PaneSurfaceRetry.delay)
                        }
                    }
                    guard let newPane else {
                        throw APIError.notFound("New pane not found after split")
                    }
                    return APIPaneInfo(
                        id: newPane.paneId,
                        index: newPane.paneIndex,
                        isActive: newPane.isActive,
                        command: newPane.command,
                        cwd: newPane.currentPath,
                        width: newPane.width,
                        height: newPane.height,
                        windowId: newPane.windowId,
                        hasAgentSession: false
                    ).toJSONValue()
                },
                onPaneSplitExtended: { [tmux, winManager] paneId, direction, path, shellCommand, sizeFraction in
                    let horizontal = direction == "right" || direction == "horizontal"
                    let target = try await Self.resolvePaneTarget(paneId, tmux: tmux)
                    let workingDirectory = path ?? FileManager.default.homeDirectoryForCurrentUser.path
                    let newPaneId = try await tmux.splitPane(
                        target.info.paneId,
                        horizontal: horizontal,
                        sizeFraction: sizeFraction,
                        workingDirectory: workingDirectory,
                        shellCommand: shellCommand,
                        expectedWorkspacePane: target.identity
                    )
                    var newPane: PaneInfo?
                    for attempt in 0..<PaneSurfaceRetry.attempts {
                        newPane = nil
                        let panes = await tmux.refreshPanes()
                        await MainActor.run { _ = winManager.updatePaneStates(from: tmux.panes) }
                        if
                            let found = panes.first(where: { $0.paneId == newPaneId }),
                            found.tmuxServerID == target.identity.serverID,
                            found.workspaceIdentity?.sessionID == target.identity.sessionID,
                            found.workspaceIdentity?.windowID == target.identity.windowID {
                            newPane = found
                            if !found.currentPath.isEmpty {
                                break
                            }
                        }
                        if attempt < PaneSurfaceRetry.attempts - 1 {
                            try await Task.sleep(for: PaneSurfaceRetry.delay)
                        }
                    }
                    guard let newPane else { throw APIError.notFound("New pane not found after split") }
                    return APIPaneInfo(
                        id: newPane.paneId,
                        index: newPane.paneIndex,
                        isActive: newPane.isActive,
                        command: newPane.command,
                        cwd: newPane.currentPath,
                        width: newPane.width,
                        height: newPane.height,
                        windowId: newPane.windowId,
                        hasAgentSession: false
                    ).toJSONValue()
                },
                onPaneSelect: { [tmux] paneId in
                    let target = try await Self.resolvePaneTarget(paneId, tmux: tmux)
                    try await tmux.selectPane(target.info.paneId, expectedWorkspacePane: target.identity)
                },
                onPaneCapture: { [tmux] paneId, scrollback in
                    let target: String = await MainActor.run {
                        paneId ?? tmux.panes.first(where: { $0.isActive && $0.isWindowActive })?.paneId ?? "%0"
                    }
                    return try await tmux.capturePaneText(target, scrollback: scrollback)
                },
                onPaneSetLayout: { [tmux] target, layout in
                    let captured = try await tmux.captureWorkspacePane(target: target)
                    try await tmux.selectLayout(target: target, layout: layout, expectedWorkspacePane: captured.identity)
                },
                onPaneSetProgress: { [tmux, winManager, weak self] state, paneId in
                    // Resolve the target pane: use the explicit ID, otherwise
                    // fall back to the globally active pane. The CLI fills
                    // `pane_id` from `$TMUX_PANE` when no `--pane` flag is
                    // given, so most calls already arrive with an explicit ID.
                    let target = try await Self.resolvePaneTarget(paneId, tmux: tmux)
                    let panes = await tmux.refreshPanes()
                    // `applyProgressUpdate` is the same path `OSC 9;4` updates
                    // travel through, so a CLI override and an OSC sequence
                    // both write to `PaneState.progress` and last-write-wins.
                    let resolved: TerminalProgressState = state ?? .removed
                    try await MainActor.run {
                        guard
                            panes.first(where: { $0.paneId == target.info.paneId })?.workspaceIdentity == target.identity,
                            tmux.panes.first(where: { $0.paneId == target.info.paneId })?.workspaceIdentity == target.identity else {
                            throw APIError.notFound("The terminal changed before progress could be applied")
                        }
                        // Reconcile pane state first so a freshly-created pane
                        // (not yet in `paneStates`) survives the early-exit
                        // guard inside `setPaneProgress`.
                        winManager.updatePaneStates(from: tmux.panes)
                        self?.applyProgressUpdate(paneId: target.info.paneId, state: resolved)
                    }
                },
                onSendText: { [tmux] text, paneId, appendEnter in
                    try await Self.sendCLIInput(paneId, tmux: tmux, text: text, key: appendEnter ? "Enter" : nil)
                },
                onSendKey: { [tmux] key, paneId in
                    try await Self.sendCLIInput(paneId, tmux: tmux, key: key)
                },
                onNotify: { [weak self, notificationService] title, body, paneId, push in
                    let agentID = await self?.agentID(forPane: paneId)
                    let notification = AgentNotificationPresentation(
                        title: title,
                        body: body,
                        paneState: nil,
                        agentID: agentID
                    )
                    let targetPane = paneId ?? "system"
                    notificationService.showNotification(targetPane, notification, nil)

                    // Forward to paired iOS viewers when --push is requested.
                    // Reuses the encrypted APNs path used by plugin events.
                    if push, let manager = await self?.connectedViewerManager {
                        await manager.sendCustomPushNotificationToAll(
                            title: title,
                            body: body,
                            paneId: paneId,
                            agentID: agentID
                        )
                    }
                },
                onEditorOpen: { [tmux, editorManager] paneId, filePath in
                    let target = try await Self.resolvePaneTarget(paneId, tmux: tmux)
                    _ = await tmux.refreshPanes()
                    try await editorManager.handleAPIEditRequest(paneId: target.info.paneId, filePath: filePath, expectedWorkspacePane: target.identity)
                },
                onIdentify: { [weak self, tmux, winManager] paneId in
                    let panes = await tmux.refreshPanes()
                    return await MainActor.run { () -> [String: JSONValue]? in
                        guard
                            let pane = paneId.flatMap({ id in panes.first(where: { $0.paneId == id }) })
                            ?? panes.first(where: { $0.isActive && $0.isWindowActive })
                        else { return nil }

                        let attached = tmux.attachedSessionNames
                        let paneInfo: APIPaneInfo = if let self {
                            self.makeAPIPaneInfo(pane: pane)
                        } else {
                            APIPaneInfo(
                                id: pane.paneId,
                                index: pane.paneIndex,
                                isActive: pane.isActive,
                                command: pane.command,
                                cwd: pane.currentPath,
                                width: pane.width,
                                height: pane.height,
                                windowId: pane.windowId,
                                hasAgentSession: winManager.paneStates[pane.paneId]?.agentSession != nil
                            )
                        }
                        return APIIdentifyInfo(
                            session: APISessionInfo(
                                id: pane.sessionName,
                                name: pane.sessionName,
                                windowCount: LocalTmuxWindow.groupPanes(panes)
                                    .filter { $0.sessionName == pane.sessionName }.count,
                                isAttached: attached.contains(pane.sessionName)
                            ),
                            window: APIWindowInfo(
                                id: pane.windowId,
                                index: pane.windowIndex,
                                name: pane.windowName,
                                paneCount: panes.filter { $0.windowId == pane.windowId }.count,
                                isActive: pane.isWindowActive,
                                sessionId: pane.sessionName
                            ),
                            pane: paneInfo
                        ).toJSONValue()
                    }
                },
                onBrowserStart: { [agentBrowser] state in
                    try await agentBrowser.prepareForAgentRequests(state: state)
                },
                onProjectList: { [weak self] in
                    // Refresh then return the merged per-plugin project list (the
                    // cores own scanning now — spec §12).
                    let projects = await self?.scanProjects() ?? []
                    return projects.map { APIProjectInfo($0).toJSONValue() }
                },
                onProjectStart: { [tmux, weak self] path, args, pluginID in
                    let url = URL(fileURLWithPath: path).standardizedFileURL
                    var isDirectory: ObjCBool = false
                    guard
                        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                        isDirectory.boolValue
                    else {
                        throw APIError.notFound("Path does not exist or is not a directory: \(path)")
                    }
                    // Resolve the launch command from the owning plugin core;
                    // fall back to the pluginID when no core/launch command is
                    // available. Native cores with Providers must use the
                    // throwing selection API so a missing default Provider is
                    // reported instead of silently launching an unconfigured CLI.
                    let core = await self?.pluginRegistry?.core(pluginID)
                    let launch = try await RoomLaunchPreparation.launchCommand(
                        core: core,
                        projectPath: url.path,
                        providerID: nil,
                        overridingArguments: args
                    )
                    let commandPath = launch?.command ?? pluginID
                    let command = LaunchCommand(
                        command: commandPath,
                        args: launch?.args ?? args,
                        env: launch?.env ?? [:],
                        unsetEnvironment: launch?.unsetEnvironment ?? []
                    )
                    let preparation = RoomLaunchPreparation(workingDirectory: url.path, launch: command)
                    #if os(macOS)
                        let vaultLaunch = try await tmux.prepareVaultLaunch(preparation)
                        let agentLaunch = vaultLaunch.agentLaunch
                    #else
                        let agentLaunch = try await MainActor.run { try tmux.agentLaunch(preparation) }
                    #endif
                    let runCommand = agentLaunch?.command ?? commandPath.posixSingleQuoted
                    let promptLaunch: TmuxService.AgentPromptLaunchContext? = launch != nil
                        ? .init(pluginID: pluginID, mode: .fresh, directory: url.path)
                        : nil
                    let created: TmuxService.CreatedRoom
                    do {
                        created = try await tmux.createSession(
                            baseName: url.lastPathComponent,
                            width: 200,
                            height: 50,
                            workingDirectory: url.path,
                            runCommand: runCommand,
                            launchPayload: agentLaunch?.payload,
                            promptLaunch: promptLaunch
                        )
                        #if os(macOS)
                            try await vaultLaunch.awaitReady()
                        #endif
                    } catch {
                        #if os(macOS)
                            vaultLaunch.cleanup()
                        #endif
                        throw error
                    }
                    let sessionName = created.sessionName
                    return APISessionInfo(
                        id: sessionName,
                        name: sessionName,
                        windowCount: 1,
                        isAttached: false
                    ).toJSONValue()
                },
                onProjectStartExtended: { [tmux, weak self] params in
                    guard let self else { throw APIError.notFound("Host is shutting down.") }
                    guard let path = params["path"]?.stringValue, !path.isEmpty else {
                        throw APIError.invalidParams("path is required.")
                    }
                    let pluginID = params["plugin_id"]?.stringValue ?? AgentLaunchDefaults.pluginID
                    let providerID = params["provider_id"]?.stringValue
                    let roomName = params["room"]?.stringValue
                    let windowName = params["name"]?.stringValue
                    let worktree = try Self.parseWorktreeParam(params["worktree"])
                    let extraArgs: [String] = if case let .array(arr) = params["args"] {
                        arr.compactMap(\.stringValue)
                    } else {
                        []
                    }

                    let core = await self.pluginRegistry?.core(pluginID)
                    let extraPluginNames = await MainActor.run { self.autoTitlePluginPlaceholderNames() }
                    if let roomName, !roomName.isEmpty {
                        // Ensure live panes are populated so `routesToDistinctDirectory` sees
                        // `roomName`'s immutable Directory anchor even right after external creation.
                        let hasCachedPanes = await MainActor.run {
                            tmux.panes.contains { $0.sessionName == roomName }
                        }
                        if !hasCachedPanes {
                            _ = await tmux.refreshPanes()
                        }
                        // Route local `start-project --room` through `TmuxWindowCreation` so
                        // distinct directories and new Git worktrees stay isolated in their
                        // own single-Directory tmux session, matching remote CLI behavior (#7a).
                        let spec = CreateTmuxWindow(
                            sessionName: roomName,
                            workingDirectory: path,
                            pluginID: pluginID,
                            providerID: providerID,
                            windowName: windowName,
                            worktree: worktree,
                            extraArgs: extraArgs.isEmpty ? nil : extraArgs
                        )
                        let createdWindow = try await TmuxWindowCreation.createWithResolvedProvider(
                            spec,
                            core: core,
                            tmux: tmux,
                            fallbackWindowName: pluginID,
                            extraPluginPlaceholderNames: extraPluginNames
                        )
                        let actualSessionName = createdWindow.sessionName
                        let created = try await tmux.captureWorkspacePane(
                            target: createdWindow.paneID,
                            expectedServerID: createdWindow.serverID
                        )
                        let panes = await tmux.refreshPanes()
                        let attached = await MainActor.run { tmux.attachedSessionNames }
                        let windowCount = LocalTmuxWindow.groupPanes(panes).filter { $0.sessionName == actualSessionName }.count
                        return [
                            "id": .string(actualSessionName),
                            "name": .string(actualSessionName),
                            "window_id": .string(created.info.windowId),
                            "window_name": .string(created.info.windowName),
                            "pane_id": .string(created.info.paneId),
                            "window_count": .int(max(windowCount, 1)),
                            "is_attached": .bool(attached.contains(actualSessionName)),
                        ]
                    }

                    let finalPrep = try await RoomLaunchPreparation.prepare(
                        path: path,
                        pluginID: pluginID,
                        requireAgentLaunch: true,
                        core: core,
                        worktree: worktree,
                        providerID: providerID,
                        overridingArguments: extraArgs
                    )
                    let effectiveLaunch = finalPrep.launch
                    let workingDir = finalPrep.workingDirectory ?? URL(fileURLWithPath: path).standardizedFileURL.path
                    let initialTitle = AgentTabAutoTitle.resolvedInitialWindowTitle(
                        explicitName: windowName,
                        worktreeName: worktree?.name,
                        hasWorktree: worktree != nil,
                        launch: effectiveLaunch,
                        fallbackName: pluginID,
                        extraPluginNames: extraPluginNames
                    )
                    #if os(macOS)
                        let vaultLaunch: TmuxService.PreparedVaultLaunch
                        do {
                            vaultLaunch = try await tmux.prepareVaultLaunch(finalPrep)
                        } catch {
                            throw finalPrep.worktreeAwareError(error)
                        }
                        let agentLaunch = vaultLaunch.agentLaunch
                    #else
                        let agentLaunch = try await MainActor.run { try tmux.agentLaunch(finalPrep) }
                    #endif
                    let baseName = URL(fileURLWithPath: workingDir).lastPathComponent
                    let created: TmuxService.CreatedRoom
                    do {
                        created = try await tmux.createSession(
                            baseName: baseName,
                            width: 200,
                            height: 50,
                            workingDirectory: workingDir,
                            runCommand: agentLaunch?.command,
                            launchPayload: agentLaunch?.payload,
                            firstWindowName: initialTitle.name ?? pluginID,
                            firstWindowTitleOrigin: initialTitle.origin,
                            promptLaunch: agentLaunch != nil ? .init(pluginID: pluginID, mode: .fresh, directory: workingDir) : nil
                        )
                        #if os(macOS)
                            try await vaultLaunch.awaitReady()
                        #endif
                    } catch {
                        #if os(macOS)
                            vaultLaunch.cleanup()
                        #endif
                        throw finalPrep.worktreeAwareError(error)
                    }
                    return APISessionInfo(
                        id: created.sessionName,
                        name: created.sessionName,
                        windowCount: 1,
                        isAttached: false
                    ).toJSONValue()
                },
                onSetEnvironment: { [tmux] sessionId, vars in
                    let target = try await tmux.captureWorkspacePane(target: TmuxService.sessionTarget(sessionId))
                    for (name, value) in vars {
                        try await tmux.setSessionEnvironment(
                            sessionName: sessionId,
                            name: name,
                            value: value,
                            expectedWorkspacePane: target.identity
                        )
                    }
                },
                onLayoutApply: {
                    [tmux, winManager, weak self] config, rebuild, detach, dryRun, lenient, requireCreate, configPath in
                    let parser = LayoutConfigParser(
                        lenient: lenient,
                        environment: ProcessInfo.processInfo.environment
                    )
                    let parsed = try parser.parse(config)
                    let driver = LayoutDriver(
                        tmuxAccessor: { tmux },
                        descriptionApplier: { description, sessionName, identity in
                            try await winManager.setSessionDescription(description, for: sessionName, expectedWorkspacePane: identity)
                        },
                        colorApplier: { color, sessionName, identity in
                            try await winManager.setSessionColor(color, for: sessionName, expectedWorkspacePane: identity)
                        },
                        progressApplier: { [weak self] progress, paneId, identity in
                            // Reconcile pane state first so newly-created
                            // panes are tracked before `setPaneProgress` runs.
                            // `applyProgressUpdate` then drives the same
                            // MirrorWindowManager → viewer push the OSC 9;4
                            // reader uses, so initial-progress in YAML lands
                            // identically to a runtime CLI call.
                            let panes = await tmux.refreshPanes()
                            try await MainActor.run {
                                guard
                                    panes.first(where: { $0.paneId == paneId })?.workspaceIdentity == identity,
                                    tmux.panes.first(where: { $0.paneId == paneId })?.workspaceIdentity == identity else {
                                    throw TmuxError.commandFailed(message: "The layout pane changed. Apply the layout again.")
                                }
                                winManager.updatePaneStates(from: tmux.panes)
                                self?.applyProgressUpdate(
                                    paneId: paneId,
                                    state: progress ?? .removed
                                )
                            }
                        }
                    )
                    let configDir = configPath.map { (URL(fileURLWithPath: $0).deletingLastPathComponent()).path }
                    // Read the command path straight from the claude-code plugin's
                    // settings.json (independent of auto-run) so the layout driver
                    // honors the user's configured `claude` command for `agent:` panes.
                    let claudeCommandPath = await ClaudeCodeSettings
                        .decode(from: self?.pluginSettingsData(id: "claude-code") ?? Data())
                        .commandPath
                    let result = try await driver.apply(
                        parsed,
                        rebuild: rebuild,
                        detach: detach,
                        dryRun: dryRun,
                        requireCreate: requireCreate,
                        configDirectory: configDir,
                        claudeCommandPath: claudeCommandPath
                    )
                    return [
                        "session_name": .string(result.sessionName),
                        "created": .bool(result.created),
                        "warnings": .array(result.warnings.map { .string($0) }),
                        "planned_actions": .array(result.plannedActions.map { .string($0) }),
                    ]
                },
                onPluginList: { [weak self] in
                    guard let registry = await self?.pluginRegistry else { return [] }
                    return await MainActor.run {
                        registry.listEntries().map { entry in
                            [
                                "id": .string(entry.id),
                                "version": .string(entry.version),
                                "enabled": .bool(entry.enabled),
                                "source": .string(entry.source),
                            ] as [String: JSONValue]
                        }
                    }
                },
                onPluginInfo: { [weak self] id in
                    await self?.pluginInfoViaCLI(id)
                },
                onPluginEnable: { [weak self] id in
                    guard let self else { return nil }
                    guard let enabled = await self.enablePluginViaCLI(id) else { return nil }
                    return ["id": .string(id), "enabled": .bool(enabled)]
                },
                onPluginDisable: { [weak self] id in
                    guard let self else { return nil }
                    guard let enabled = await self.disablePluginViaCLI(id) else { return nil }
                    return ["id": .string(id), "enabled": .bool(enabled)]
                },
                onPluginLogs: { [weak self] id, lines in
                    await self?.pluginLogsViaCLI(id, lines: lines)
                },
                onPluginCall: { [weak self] id, method, json, configRoot in
                    guard let self else { return .unknownPlugin }
                    return await self.pluginCallViaCLI(
                        id,
                        method: method,
                        json: json,
                        configRoot: configRoot
                    )
                },
                onPluginInstall: { [weak self] urlString, trustConfirmed in
                    guard let self else { return .failed("Coordinator deallocated") }
                    guard let url = URL(string: urlString) else {
                        return .failed("Invalid URL: \(urlString)")
                    }
                    let result = await self.installPluginFromURL(url, trustConfirmed: trustConfirmed)
                    switch result {
                    case let .success(outcome):
                        switch outcome {
                        case let .needsTrust(trust):
                            let details: [String: JSONValue] = [
                                "id": .string(trust.id),
                                "displayName": .string(trust.displayName),
                                "version": .string(trust.version),
                                "publisher": trust.publisher.map { .string($0) } ?? .null,
                                "sourceURL": .string(trust.sourceURL.absoluteString),
                                "bundleURL": trust.bundleURL.map { .string($0.absoluteString) } ?? .null,
                                "bundleSHA256": trust.bundleSHA256.map { .string($0) } ?? .null,
                                "bundleSizeBytes": trust.bundleSizeBytes.map { .int($0) } ?? .null,
                            ]
                            return .needsTrust(details)
                        case let .installed(id):
                            return .installed(id: id)
                        }
                    case let .failure(error):
                        return .failed(String(describing: error))
                    }
                },
                onPluginInstallZip: { [weak self] path, trustConfirmed in
                    guard let self else { return .failed("Coordinator deallocated") }
                    let zip = URL(fileURLWithPath: path)
                    let result = await self.installPluginFromZip(zip, trustConfirmed: trustConfirmed)
                    switch result {
                    case let .success(outcome):
                        switch outcome {
                        case let .needsTrust(trust):
                            // Local file: surface the path (no remote URL / SHA-256).
                            let details: [String: JSONValue] = [
                                "id": .string(trust.id),
                                "displayName": .string(trust.displayName),
                                "version": .string(trust.version),
                                "publisher": trust.publisher.map { .string($0) } ?? .null,
                                "sourceURL": .string(trust.sourceURL.path),
                                "bundleURL": .null,
                                "bundleSHA256": .null,
                                "bundleSizeBytes": trust.bundleSizeBytes.map { .int($0) } ?? .null,
                            ]
                            return .needsTrust(details)
                        case let .installed(id):
                            return .installed(id: id)
                        }
                    case let .failure(error):
                        return .failed(String(describing: error))
                    }
                },
                onPluginRemove: { [weak self] pluginId, deleteState in
                    guard let self else { return .failed("Coordinator deallocated") }
                    // Bundled plugins refuse removal.
                    if await self.isBundledPlugin(id: pluginId) {
                        return .bundledRefusal
                    }
                    let result = await self.removePlugin(id: pluginId, deleteState: deleteState)
                    switch result {
                    case .success: return .ok
                    case let .failure(error): return .failed(String(describing: error))
                    }
                },
                onPluginUpdate: { [weak self] pluginId, apply in
                    guard let self else { return [] }
                    let updates = await self.checkPluginUpdates()
                    let filtered = pluginId.map { id in updates.filter { $0.id == id } } ?? updates

                    guard apply else {
                        // List-only path (no changes)
                        return filtered.map { update in
                            [
                                "id": .string(update.id),
                                "currentVersion": .string(update.currentVersion),
                                "newVersion": .string(update.newVersion),
                                "sourceChanged": .bool(update.sourceChanged),
                            ]
                        }
                    }

                    guard let manager = await self.pluginUpdateManager else { return [] }
                    var results: [[String: JSONValue]] = []

                    for update in filtered {
                        var row: [String: JSONValue] = [
                            "id": .string(update.id),
                            "currentVersion": .string(update.currentVersion),
                            "newVersion": .string(update.newVersion),
                            "sourceChanged": .bool(update.sourceChanged),
                        ]
                        switch await manager.applyUpdateSerialized(update) {
                        case let .applied(needsAppRestart):
                            row["applied"] = .bool(true)
                            if needsAppRestart {
                                row["note"] = .string("restart CtrlX to load the new sidecar")
                            }
                        case .skippedSourceChanged:
                            row["applied"] = .bool(false)
                            row["note"] = .string("source-changed: needs manual re-install to trust new source")
                        case let .failed(message):
                            row["applied"] = .bool(false)
                            row["note"] = .string(message)
                        }
                        results.append(row)
                    }
                    return results
                }
            )
        }

        /// Starts the API socket server, wires router callbacks, and configures env vars.
        private func setupAPIServer() async {
            let manager = editorSessionManager

            // When editor sessions change, push updated state to viewers
            manager.onSessionChanged = { [weak self] in
                await self?.connectedViewerManager?.pushSessionStateToAll()
            }

            let editorManager = editorSessionManager
            editorManager.currentPaneIdentity = { [weak tmuxService] paneID in
                tmuxService?.panes.first(where: { $0.paneId == paneID })?.workspaceIdentity
            }
            editorManager.onSessionInvalidated = { [weak self] editor, text in
                self?.recoveredWorkspaceDrafts.retainInvalidatedEditor(editor, text: text)
            }
            let router = makeAPIRouter()
            liveRouter = router

            // Set the router as the request handler on the socket server
            await apiSocketServer.setRequestHandler { [weak self, agentSimulator] request, peer in
                if let targetHost = CLIRemoteHostBridge.remoteHostID(in: request) {
                    guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                    return await CLIRemoteHostBridge.handle(request, pairID: targetHost, peer: peer, coordinator: self)
                }
                #if DEBUG
                    if
                        request.method == "e2e.openPaneFiles",
                        CommandLine.arguments.contains("--e2e-test"),
                        CommandLine.arguments.contains("--e2e-api-socket") {
                        guard
                            let session = request.params["session_name"]?.stringValue,
                            let pane = request.params["pane_id"]?.stringValue else {
                            return .invalidParams(id: request.id, "A session and source pane are required.")
                        }
                        guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                        do {
                            let tab = try await self.hostFileTabs.open(sessionName: session, paneID: pane)
                            return .init(id: request.id, result: ["pane_id": .string(tab.sourcePaneID ?? "")])
                        } catch {
                            return .internalError(id: request.id, error.localizedDescription)
                        }
                    }
                #endif
                if RoomNotesCLIService.methods.contains(request.method) {
                    guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                    return await self.notesCLI.handle(request)
                }
                if AgentPluginCLIService.methods.contains(request.method) {
                    guard let installations = await self?.agentPluginInstallations else { return .internalError(id: request.id, "Agent plugin maintenance is still starting on this Mac.") }
                    return await AgentPluginCLIService.handle(request, installations: installations)
                }
                if ["host.list", "host.workspace"].contains(request.method) {
                    guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                    return await self.handleHostDiagnostics(request)
                }
                if HostUtilityCLIService.methods.contains(request.method) {
                    guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                    let configuration = await MainActor.run { (self.settings.externalServerURL, self.settings.pairedHosts.map(\.id)) }
                    return await self.utilityCLI.handle(request, server: configuration.0, hostIDs: configuration.1)
                }
                if OrbieQueryService.methods.contains(request.method) {
                    guard let service = await self?.orbieQueries, let ingress = await self?.ingressSocketServer else { return .internalError(id: request.id, "Orbie is still starting on this Mac.") }
                    do { try await ingress.waitForPendingFrames() }
                    catch { return .internalError(id: request.id, "Could not verify pending Agent events. Try again after Orbie refreshes.") }
                    return await service.handle(request, peer: peer)
                }
                if AgentControlCLIService.methods.contains(request.method) {
                    guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                    return await AgentControlCLIService.handle(request, peer: peer, coordinator: self)
                }
                if WorkflowOperatorCLIService.methods.contains(request.method) {
                    guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                    return await WorkflowOperatorCLIService.handle(request, peer: peer, coordinator: self)
                }
                if AgentScheduleCLIService.methods.contains(request.method) {
                    guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                    return await AgentScheduleCLIService.handle(request, peer: peer, coordinator: self)
                }
                if OrbiterCLIService.methods.contains(request.method) {
                    guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                    return await OrbiterCLIService.handle(request, peer: peer, coordinator: self)
                }
                if FilesCLIService.methods.contains(request.method) {
                    guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                    return await FilesCLIService.handle(request, peer: peer, coordinator: self)
                }
                if HostOpsCLIService.methods.contains(request.method) {
                    guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                    return await HostOpsCLIService.handle(request, peer: peer, coordinator: self)
                }
                if SwiftBuildQueueCLIService.methods.contains(request.method) {
                    guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                    let authorizer = await MainActor.run { self.makeCLICallerAuthorizer() }
                    let queue = self.swiftBuildQueue
                    return await SwiftBuildQueueCLIService.handle(
                        request,
                        peer: peer,
                        service: queue,
                        authorizer: authorizer,
                        persistConfiguration: { [weak self] updated in
                            self?.settings.applySwiftBuildQueueConfiguration(updated)
                        }
                    )
                }
                if AgentCLIService.methods.contains(request.method) {
                    guard let service = await self?.agentCLI else { return .internalError(id: request.id, "Agent commands are starting.") }
                    return await service.handle(request, peer: peer)
                }
                if request.method == "simulator.action" {
                    return await agentSimulator.handle(request)
                }
                if ["workflow.finish", "workflow.exitLoop", "workflow.returnToLoop", "workflow.completeStep", "workflow.attachments", "workflow.status"].contains(request.method) {
                    guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                    return await self.handleWorkflowAgentCommand(request, peer: peer)
                }
                if request.method == "handoff.read" {
                    guard let self else { return .internalError(id: request.id, "Host is shutting down.") }
                    return await self.handleHandoffContextRead(request, peer: peer)
                }
                return await router.handleRequest(request)
            }

            await apiSocketServer.setStreamRequestHandler { [weak self] request, peer, writer in
                guard let self else {
                    _ = await writer.sendHandshake(.internalError(id: request.id, "Host is shutting down."))
                    await writer.finish(id: request.id, reason: "shutdown")
                    return
                }
                if request.method == "files.upload.stream" {
                    if let pairID = CLIRemoteHostBridge.remoteHostID(in: request) {
                        await CLIRemoteHostBridge.handleStreamingUpload(request, pairID: pairID, peer: peer, writer: writer, coordinator: self)
                    } else {
                        await FilesCLIService.handleStreamingUpload(request, peer: peer, writer: writer, coordinator: self)
                    }
                    return
                }
                if SwiftBuildQueueCLIService.streamMethods.contains(request.method) {
                    if CLIRemoteHostBridge.remoteHostID(in: request) != nil {
                        _ = await writer.sendHandshake(.invalidParams(id: request.id, "Swift build queue streams are local-Host only."))
                        await writer.finish(id: request.id, reason: "invalid_params")
                        return
                    }
                    let authorizer = await MainActor.run { self.makeCLICallerAuthorizer() }
                    await SwiftBuildQueueCLIService.handleStream(
                        request,
                        peer: peer,
                        writer: writer,
                        service: self.swiftBuildQueue,
                        authorizer: authorizer
                    )
                    return
                }
                await APISubscriptionHub.handle(request, peer: peer, writer: writer, coordinator: self)
            }

            // Start the socket server (use separate path in E2E to avoid conflicts)
            let isE2E = CommandLine.arguments.contains("--e2e-test")
            var socketPath = NSTemporaryDirectory() + (isE2E ? "ctrlx-e2e.sock" : "ctrlx.sock")
            if
                isE2E, let index = CommandLine.arguments.firstIndex(of: "--e2e-api-socket"),
                index + 1 < CommandLine.arguments.count {
                socketPath = CommandLine.arguments[index + 1]
            }
            do {
                try await apiSocketServer.start(socketPath)
            } catch {
                logger.error("Failed to start API socket server: \(error)")
                return
            }

            // Set the VISUAL env var on TmuxService so new sessions use our CLI.
            // The CLI is expected to be in the app bundle's MacOS directory.
            if let editorURL = Bundle.main.url(forAuxiliaryExecutable: "CtrlXCLI") {
                tmuxService.editorCLIPath = editorURL.path
                tmuxService.apiSocketPath = socketPath
                logger.info("CtrlXCLI path: \(editorURL.path)")
            } else {
                logger.warning("CtrlXCLI not found in app bundle")
            }
        }

        private func initializeServices() async {
            // Create E2EEService if not already created
            if e2eeService == nil {
                do {
                    let e2ee = try await E2EEService()
                    e2eeService = e2ee
                    keyPair = e2ee.storedKeyPair
                } catch {
                    logger.error("Failed to create E2EEService: \(error)")
                }
            }

            // Ensure PairingManager has the E2EEService
            if let service = e2eeService, pairingManager == nil {
                let manager = PairingManager(settings: settings, e2eeService: service)
                pairingManager = manager
                configurePairingManagerCallbacks(manager)
                manager.resumeReviewInvitation()
            }
        }

        private func createPairingManager() -> PairingManager {
            // Create E2EEService synchronously with a generated key pair
            // This will be properly initialized with keychain persistence in initializeServices()
            let service: E2EEService
            if let existingService = e2eeService {
                service = existingService
            } else {
                // Generate a temporary key pair for initial setup
                let newKeyPair = StoredKeyPair.generateNew()
                service = E2EEService(keyPair: newKeyPair)
                e2eeService = service
                keyPair = newKeyPair
            }

            let manager = PairingManager(settings: settings, e2eeService: service)
            pairingManager = manager
            configurePairingManagerCallbacks(manager)
            manager.resumeReviewInvitation()

            return manager
        }

        private func configurePairingManagerCallbacks(_ manager: PairingManager) {
            manager.onViewerPaired = { [weak self] viewer in
                Task { @MainActor in
                    await self?.connectToNewlyPairedViewer(viewer)
                }
            }
            manager.onViewersUnpaired = { [weak self] deviceIDs in
                guard let self else { return }
                for deviceID in deviceIDs {
                    await self.connectedViewerManager?.disconnect(from: deviceID)
                    await self.hostEgressGateway.resetViewer(viewerID: deviceID)
                    try? await self.agentWorkflowDelegatedStore?.revokeCoordinator(pairID: deviceID)
                }
            }
        }

        private func setupConnectedViewerManager() async {
            guard let e2eeService, let keyPair else {
                let errorMsg = "Remote access unavailable: encryption failed to initialize"
                logger.error("Cannot set up ConnectedViewerManager: E2EE not initialized")
                setupError = errorMsg
                return
            }

            let connectionManager = ConnectedViewerManager(
                settings: settings,
                e2eeService: e2eeService,
                keyPair: keyPair
            )
            connectionManager.configureEgressGateway(hostEgressGateway)
            connectedViewerManager = connectionManager
            await syncHostEgressGatewayPolicy()

            ctrlXAppUpdateService.onStateChange = { [weak self] in
                guard let self, let connectionManager = self.connectedViewerManager else { return }
                Task { await connectionManager.pushSessionStateToAll() }
            }

            // Outgoing pushes carry the host's current needs-attention count as
            // the iOS app icon badge. The same provider feeds silent badge
            // updates broadcast on markRoomHandled.
            connectionManager.pendingSessionCountProvider = { [windowManager] in
                windowManager.pendingSessionCount
            }

            // Plugin runtime ↔ iOS bridge (additive, in-process plugin path):
            // route an inbound plugin response submission to the owning core's
            // `deliverResponse`, and feed the enabled-plugin presentation set so
            // each viewer receives it on connect. Blocking answers (permission /
            // question / plan) are gated on the pane's open form still matching
            // the submitted request id — an actionable push notification can be
            // answered long after the form was retracted, and a stale answer
            // would inject keystrokes into whatever the pane shows now (#710).
            connectionManager.onAgentResponseSubmission = { [weak self] submission in
                if let binding = submission.notificationBinding {
                    guard
                        let self, binding.pluginID == submission.pluginId,
                        let live = windowManager.currentAgentBinding(forPane: submission.sessionId),
                        live.runtimeID == binding.runtimeID, live.pluginID == binding.pluginID,
                        binding.matches(agentID: self.agentID(forPane: submission.sessionId), pane: windowManager.paneStates[submission.sessionId]) else { return }
                }
                let openFormRequestID = self?.windowManager
                    .paneStates[submission.sessionId]?.agentSession?.state.openForm?.requestID
                guard
                    AgentResponseSubmissionGuard.shouldDeliver(
                        response: submission.response,
                        openFormRequestID: openFormRequestID,
                        submittedRequestID: submission.requestId
                    ) else {
                    self?.logger.info(
                        "Dropping stale agent response submission",
                        metadata: [
                            "requestId": "\(submission.requestId)",
                            "openForm": "\(openFormRequestID ?? "none")",
                        ]
                    )
                    return
                }
                await self?.deliverPluginResponse(
                    pluginID: submission.pluginId,
                    sessionID: submission.sessionId,
                    requestID: submission.requestId,
                    response: submission.response,
                    expectedWorkspacePane: submission.expectedWorkspacePane
                )
            }
            connectionManager.presentationsProvider = { [weak self] in
                self?.pluginPresentations() ?? []
            }

            // Refresh the license status when the relay reports the host's
            // subscription is no longer active, so the License section reflects
            // the change without waiting for the next periodic refresh.
            connectionManager.onSubscriptionRequired = { [weak self] in
                Task { [weak self] in
                    await self?.licenseManager.refreshStatus()
                }
            }

            // A successful activation (or `refreshStatus()` observing
            // expired→active) must resume any pairs the relay blocked while
            // this host had no active subscription — see
            // `LicenseManager.onActivationSuccess`. `ConnectedViewer.disconnect()`
            // sets `shouldReconnect = false` on a relay-initiated block and
            // nothing else re-enables it, so without this a resubscribed host
            // would stay disconnected until the app relaunches. A registration
            // the relay blocked the same way (the sticky "Subscription
            // required" error in the pairing section) retries immediately too.
            licenseManager.onActivationSuccess = { [weak self] in
                Task { [weak self] in
                    await self?.connectedViewerManager?.enableReconnectAndRetryAll()
                }
                Task { [weak self] in
                    await self?.pairingManager?.retryAfterSubscriptionRestored()
                }
            }

            // Configure terminal stream service with connection manager
            await terminalStreamService.configureWithConnectionManager(
                connectionManager: connectionManager,
                paneStreamManager: paneStreamManager
            )
            agentBrowser.resolveResourceRoom = { [weak self] id in
                guard let self else { throw CancellationError() }
                return try self.resourceRooms.resolve(id)
            }
            agentBrowser.onTabsChanged = { [weak self, weak connectionManager] in
                self?.refreshResourceRooms()
                Task { await connectionManager?.pushSessionStateToAll() }
            }
            agentBrowser.sendBrowserAudio = { [weak connectionManager] viewerID, message in
                await connectionManager?.connection(for: viewerID)?.sendBrowserAudio(message)
            }
            hostFileTabs.onChange = { [weak self, weak connectionManager] in
                self?.refreshResourceRooms()
                Task { await connectionManager?.pushSessionStateToAll() }
            }
            agentSimulator.onTabsChanged = { [weak self, weak connectionManager] in
                self?.refreshResourceRooms()
                Task { await connectionManager?.pushSessionStateToAll() }
            }
            connectionManager.onViewerUnavailable = { [weak terminalStreamService, weak self] viewerId in
                self?.agentBrowser.disconnectBrowserViewer(viewerId)
                self?.agentSimulator.disconnectSimulatorViewer(viewerId)
                await terminalStreamService?.stopStreams(for: viewerId)
            }

            // Wire terminal notification display (fires for any monitored pane, regardless of streaming)
            let notificationService = terminalNotificationService
            await paneStreamManager.setOnNotification { [weak self] paneId, notification in
                notificationService.showNotification(paneId, AgentNotificationPresentation(
                    title: notification.title ?? "Terminal",
                    body: notification.body,
                    paneState: nil,
                    agentID: self?.agentID(forPane: paneId)
                ), nil)
            }

            // Wire title changes from background notification readers to window manager
            let wm = windowManager
            await paneStreamManager.setOnTitleChange { paneId, _, title in
                wm.updateTerminalTitle(paneId: paneId, title: title)
            }

            // Wire OSC 9;4 progress updates to the sidebar progress bar.
            await paneStreamManager.setOnProgress { [weak self] paneId, state in
                self?.applyProgressUpdate(paneId: paneId, state: state)
            }
            await paneStreamManager.setOnCodexStartupHookReview { [weak self] paneID in
                do {
                    try await self?.skipCodexStartupHookReview(paneID: paneID)
                } catch {
                    self?.logger.debug("Left Codex startup hook review to the user: \(error)")
                }
            }

            // Start notification-only readers for all discovered panes
            let initialPanes = await tmuxService.refreshPanes()
            updateResourceRooms(initialPanes)
            agentBrowser.updateBrowserRoutes(initialPanes)
            hostFileTabs.updateRoutes(initialPanes)
            agentSimulator.updateSimulatorRoutes(initialPanes)
            windowManager.updatePaneStates(from: initialPanes)
            await windowManager.refreshGitBranches()
            await paneStreamManager.startMonitoring(panes: initialPanes)
            await paneStreamManager.startPeriodicPaneRefresh(tmuxService: tmuxService)

            // Detect coding-agent instances already running in tmux panes, using
            // each enabled plugin's manifest `process_names` (spec §6). The same
            // reconciliation runs every ten seconds after setup completes.
            let processNames = pluginRegistry?.processNamesByPlugin ?? [:]
            await windowManager.refreshDetectedAgentSessions(processNamesByPlugin: processNames)

            // Connect pane stream manager to window manager for view injection
            windowManager.paneStreamManager = paneStreamManager

            // Set up real-time session cleanup when panes change
            let winManager = windowManager
            let tmuxForCleanup = tmuxService
            let terminalStreaming = terminalStreamService
            let paneStreaming = paneStreamManager
            await controlClientManager.setOnPanesChanged { @MainActor [weak self] in
                Task {
                    let panes = await tmuxForCleanup.refreshPanes()
                    self?.updateResourceRooms(panes)
                    self?.agentBrowser.updateBrowserRoutes(panes)
                    self?.hostFileTabs.updateRoutes(panes)
                    self?.agentSimulator.updateSimulatorRoutes(panes)
                    winManager.updatePaneStates(from: panes, observedAt: tmuxForCleanup.lastRefreshStartedAt)
                    await terminalStreaming.stopStreamsForClosedPanes(currentPanes: panes)
                    await paneStreaming.updateMonitoring(panes: panes)
                }
            }

            // Create command executor
            let executor = TmuxCommandExecutor(
                tmuxService: tmuxService,
                didFit: { [weak paneStreamManager] in await paneStreamManager?.applyFittedDimensions($0) },
                onPaneUserInteraction: { [weak self] target, expectedWorkspacePane, scope in
                    Task { @MainActor [weak self] in
                        self?.scheduleTerminalTargetUserInteraction(
                            target: target,
                            expectedWorkspacePane: expectedWorkspacePane,
                            scope: scope
                        )
                    }
                },
                sendKeystrokesIfConnected: { [weak paneStreamManager] paneId, keys, expectedWorkspacePane in
                    guard let paneStreamManager else { return false }
                    return try await paneStreamManager.sendKeystrokesIfConnected(
                        paneId: paneId,
                        keys: keys,
                        expectedWorkspacePane: expectedWorkspacePane
                    )
                }
            ) { [weak paneStreamManager] paneId, data, expectedWorkspacePane in
                guard let paneStreamManager else { return false }
                return try await paneStreamManager.sendRawBytesIfConnected(paneId: paneId, data: data, expectedWorkspacePane: expectedWorkspacePane)
            }
            commandExecutor = executor
            connectionManager.configureTerminalRuntime(terminalStreamService, executor: executor)
            connectionManager.onTerminalLayoutChanged = { [weak self, weak connectionManager] in
                guard !Task.isCancelled, let self else { return }
                let panes = await self.tmuxService.refreshPanes()
                guard !Task.isCancelled else { return }
                self.windowManager.updatePaneStates(from: panes, observedAt: self.tmuxService.lastRefreshStartedAt)
                await self.paneStreamManager.updateMonitoring(panes: panes)
                guard !Task.isCancelled else { return }
                connectionManager?.enqueueSessionStateBroadcast()
            }
            connectionManager.onTerminalSelectionChanged = { [weak self] in
                guard !Task.isCancelled, let self else { return }
                let panes = await self.tmuxService.refreshPanes()
                guard !Task.isCancelled else { return }
                self.windowManager.updatePaneStates(from: panes)
            }

            // Set up command handler - called when any viewer sends a command
            let streamService = terminalStreamService
            let tmux = tmuxService
            let editorManager = editorSessionManager
            connectionManager.onCommand = { [weak self, executor, streamService, tmux, winManager, editorManager, paneStreaming, weak connectionManager] viewerId, command in
                if case let .manageRoomNotes(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        return try CommandResponseMessage(commandId: command.id, success: true, roomNotes: await self.handleRoomNotes(spec, senderID: viewerId))
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .manageArchivedAgents(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        return try CommandResponseMessage(commandId: command.id, success: true, archivedAgents: await self.handleArchivedAgents(spec, senderID: viewerId))
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .resourceTab(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        return try CommandResponseMessage(commandId: command.id, success: true, resourceTab: await self.handleResourceTab(spec))
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .manageAgentChat(spec) = command.command {
                    guard let self, let senderKeyID = connectionManager?.connection(for: viewerId)?.e2eeService.keyId else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        return try await CommandResponseMessage(commandId: command.id, success: true, agentChat: self.handleAgentChat(spec, commandID: command.id, senderKeyID: senderKeyID))
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .manageOrbieChat(spec) = command.command {
                    guard let self, let senderKeyID = connectionManager?.connection(for: viewerId)?.e2eeService.keyId else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        return try await CommandResponseMessage(commandId: command.id, success: true, orbieChat: self.handleOrbieChat(spec, commandID: command.id, senderKeyID: senderKeyID))
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .manageAgentWorkflows(spec) = command.command {
                    guard let self, let conn = connectionManager?.connection(for: viewerId) else { return .failure(for: command.id, error: "Host unavailable.") }
                    let senderKeyID = conn.e2eeService.keyId
                    let caller = conn.livePartnerIdentity.map {
                        DelegatedWorkflowCaller(pairID: viewerId, publicKey: $0.publicKey, keyID: $0.keyID)
                    }
                    do {
                        return try await CommandResponseMessage(
                            commandId: command.id,
                            success: true,
                            agentWorkflow: handleAgentWorkflowRequest(
                                spec,
                                operatorName: "Viewer \(senderKeyID.prefix(8))",
                                delegatedCaller: caller
                            )
                        )
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .manageAgentSchedules(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        return try await CommandResponseMessage(
                            commandId: command.id,
                            success: true,
                            agentSchedule: handleAgentScheduleRequest(spec)
                        )
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .manageWorkspaceRooms(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        let response = try await self.handleManageWorkspaceRooms(spec)
                        return CommandResponseMessage(commandId: command.id, success: true, workspaceRooms: response)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .trustAgentHooks(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        let result = try await self.handleTrustAgentHooks(spec, paneID: command.paneId)
                        return CommandResponseMessage(
                            commandId: command.id,
                            success: true,
                            agentHookTrust: result,
                            agentHooksRefreshed: spec.refreshIfTrusted == true && result == .alreadyTrusted
                        )
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .setAgentModelShortcuts(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        let value = try await self.handleSetAgentModelShortcuts(spec, paneID: command.paneId)
                        return CommandResponseMessage(commandId: command.id, success: true, agentModelShortcutPreferences: value)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .agentModelControls(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        return try await CommandResponseMessage(
                            commandId: command.id,
                            success: true,
                            agentModels: self.handleAgentModels(spec, paneID: command.paneId, requireActivePane: true)
                        )
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case .readDashboard = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        return try await CommandResponseMessage(commandId: command.id, success: true, dashboard: self.dashboardSnapshot())
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case .checkCtrlXAppUpdate = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    await self.ctrlXAppUpdateService.refresh()
                    return CommandResponseMessage(
                        commandId: command.id,
                        success: true,
                        ctrlXAppUpdate: self.ctrlXAppUpdateService.state
                    )
                }
                if case let .installCtrlXAppUpdate(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        try await self.ctrlXAppUpdateService.install(version: spec.version, build: spec.build)
                        return CommandResponseMessage(
                            commandId: command.id,
                            success: true,
                            ctrlXAppUpdate: self.ctrlXAppUpdateService.state
                        )
                    } catch {
                        return CommandResponseMessage(
                            commandId: command.id,
                            success: false,
                            error: error.localizedDescription,
                            ctrlXAppUpdate: self.ctrlXAppUpdateService.state
                        )
                    }
                }
                if case let .controlSimulator(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        let result = try await self.agentSimulator.controlSimulator(spec, viewerID: viewerId)
                        if Self.isSimulatorUserInteraction(spec.operation) {
                            self.recordRoomUserInteraction(sessionName: spec.sessionName)
                        }
                        return CommandResponseMessage(commandId: command.id, success: true, simulatorControl: result)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .browseSimulator(spec) = command.command {
                    guard let self, self.resourceRooms.sessions.contains(where: { $0.name == spec.sessionName }) else {
                        return .failure(for: command.id, error: "Session no longer exists.")
                    }
                    do {
                        let result = try await self.agentSimulator.handleSimulator(spec, viewerID: viewerId)
                        return CommandResponseMessage(commandId: command.id, success: true, simulator: result)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .closeSimulator(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        try await self.agentSimulator.closeSimulator(spec)
                        return .success(for: command.id)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .openPaneSimulator(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        let tab = try await self.agentSimulator.openPaneSimulator(spec, expectedWorkspacePane: command.expectedWorkspacePane)
                        self.recordRoomUserInteraction(paneID: spec.sourcePaneID, sessionName: spec.sessionName)
                        return CommandResponseMessage(commandId: command.id, success: true, simulatorTab: tab)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .browseBrowser(spec) = command.command {
                    guard let self, self.resourceRooms.sessions.contains(where: { $0.name == spec.sessionName }) else {
                        return .failure(for: command.id, error: "Session no longer exists.")
                    }
                    do {
                        let result = try await self.agentBrowser.handleBrowser(spec, viewerID: viewerId)
                        if Self.isBrowserUserInteraction(spec.operation) {
                            self.recordRoomUserInteraction(sessionName: spec.sessionName)
                        }
                        return CommandResponseMessage(commandId: command.id, success: true, browser: result)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .listSessionDirectories(spec) = command.command {
                    return await RoomDirectoryResolver.respond(to: command, request: spec)
                }
                if case let .createSessionDirectory(spec) = command.command {
                    return await RoomDirectoryResolver.respond(to: command, request: spec)
                }
                if case let .prepareSessionWorktree(spec) = command.command {
                    do {
                        let plan = try await RoomLaunchPreparation.inspectWorktree(path: spec.path)
                        return CommandResponseMessage(commandId: command.id, success: true, sessionWorktree: plan)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .browseFiles(spec) = command.command {
                    do {
                        if case let .tabs(operation) = spec.operation {
                            guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                            let response = try await self.hostFileTabs.handle(operation, paneID: command.paneId, expectedWorkspacePane: command.expectedWorkspacePane)
                            if case .open = operation {
                                self.recordRoomUserInteraction(paneID: command.paneId)
                            }
                            return CommandResponseMessage(commandId: command.id, success: true, fileBrowser: response)
                        }
                        let source = FileBrowserSource.local(paneID: command.paneId, tmux: tmux, windows: winManager, expectedWorkspacePane: command.expectedWorkspacePane)
                        let response: FileBrowserResponse
                        if
                            case let .download(path, offset, revision) = spec.operation,
                            let maxChunkBytes = spec.maxChunkBytes,
                            let downloadChunk = source.downloadChunk {
                            response = try await downloadChunk(path, offset, revision, maxChunkBytes)
                        } else {
                            response = try await source.request(spec.operation)
                        }
                        if Self.isFileBrowserUserInteraction(spec.operation) {
                            self?.recordFileBrowserUserInteraction(
                                paneID: command.paneId,
                                resourceSessionID: spec.resourceSessionID
                            )
                        }
                        return CommandResponseMessage(commandId: command.id, success: true, fileBrowser: response)
                    } catch {
                        return .failure(for: command.id, error: error.localizedDescription)
                    }
                }
                // Handle stream commands
                if case let .startTerminalStream(spec) = command.command {
                    return await Self.handleStartStream(
                        command: command,
                        spec: spec,
                        viewerId: viewerId,
                        streamService: streamService
                    )
                }
                if case let .stopTerminalStream(spec) = command.command {
                    await streamService.stopStreaming(
                        paneId: command.paneId,
                        viewerId: viewerId,
                        leaseId: spec.leaseId
                    )
                    return .success(for: command.id)
                }

                if case let .moveAgentTab(spec) = command.command {
                    do {
                        guard let self, command.paneId == spec.paneID, command.expectedWorkspacePane == spec.source else {
                            return .failure(for: command.id, error: "The original Agent tab could not be verified.")
                        }
                        try await self.moveAgentTab(spec)
                        return .success(for: command.id)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }

                if case let .editSessionTabLayout(spec) = command.command {
                    do {
                        guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                        try await self.editRoomTabLayout(spec)
                        return .success(for: command.id)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }

                // The Host is the sole authority for shared terminal layout.
                // Viewers submit logical window IDs; the Host validates them,
                // assigns the revision and republishes the canonical snapshot.
                if case let .setSharedTerminalLayout(spec) = command.command {
                    return await Self.handleSharedTerminalLayout(
                        command: command, spec: spec, tmuxService: tmux,
                        windowManager: winManager, connectionManager: connectionManager
                    )
                }

                // A Viewer may resize only through its explicit toolbar action.
                // The executor rejects unmarked legacy automatic requests. On
                // success, publish the layout refreshed by `fitWindow` so
                // the Host and every Viewer converge on the new shared grid.
                if case .resizeTmuxPane = command.command {
                    let response = await executor.execute(command)
                    if response.success {
                        let allPanes = tmux.panes
                        winManager.updatePaneStates(from: allPanes)
                        await paneStreaming.updateMonitoring(panes: allPanes)
                        await connectionManager?.pushSessionStateToAll()
                    }
                    return response
                }

                // Handle create session command
                if case let .createTmuxSession(spec) = command.command {
                    do {
                        guard let self else {
                            return .failure(for: command.id, error: "Host unavailable.")
                        }
                        let response = try await Self.executeRemoteCreateSession(
                            command: command,
                            spec: spec,
                            gate: self.roomCreationGate,
                            tmuxService: tmux,
                            core: self.pluginRegistry?.core(spec.pluginID),
                            defaultCommand: self.pluginRegistry?.manifest(spec.pluginID)?.processNames.first,
                            modelShortcutDefaults: { self.newAgentModelShortcuts(pluginID: spec.pluginID, providerID: spec.providerID, workingDirectory: spec.workingDirectory) },
                            resolvedModelShortcutDefaults: { prepared in
                                self.newAgentModelShortcuts(
                                    pluginID: spec.pluginID,
                                    providerID: spec.providerID,
                                    workingDirectory: prepared.workingDirectory ?? spec.workingDirectory,
                                    prepared: prepared
                                )
                            },
                            modelPreferences: self.agentModelPreferences,
                            hostID: self.workspaceRecovery?.hostID
                        )
                        if response.success {
                            if let paneId = response.paneId {
                                let panes = await tmux.refreshPanes()
                                self.updateResourceRooms(panes)
                                winManager.updatePaneStates(from: panes)
                                self.recordRoomUserInteraction(paneID: paneId)
                            }
                            await self.connectedViewerManager?.pushSessionStateToAll()
                        }
                        return response
                    } catch {
                        return .failure(for: command.id, error: RoomLaunchPreparation.remoteFailureMessage(for: error))
                    }
                }

                // Handle yolo mode toggle
                if case let .setYoloMode(spec) = command.command {
                    guard winManager.setYoloMode(enabled: spec.enabled, for: command.paneId, expectedWorkspacePane: command.expectedWorkspacePane) else {
                        return .failure(for: command.id, error: "The terminal changed. Select the restored terminal and try again.")
                    }
                    // #315: enabling yolo immediately approves a permission form that
                    // was already open (it arrived before yolo was on). The pending
                    // approval is read from the session's `state` — an
                    // `awaitingPermission` that's auto-approvable. Deliver the
                    // approval to the owning core and move the session to `.working`,
                    // which retracts the form (a non-awaiting state IS the retract).
                    if
                        spec.enabled,
                        let session = winManager.paneStates[command.paneId]?.agentSession,
                        case let .awaitingPermission(permission, requestID) = session.state,
                        permission.isAutoApprovable {
                        let originalPane = winManager.paneStates[command.paneId]
                        let delivered = await self?.deliverPluginResponse(
                            pluginID: session.pluginID,
                            sessionID: command.paneId,
                            requestID: requestID,
                            response: .permission(decision: .allow, appliedSuggestionID: nil),
                            expectedWorkspacePane: command.expectedWorkspacePane,
                            automatic: true
                        ) ?? false
                        if
                            delivered,
                            let originalPane,
                            let context = try? PluginResponseContext(pluginID: session.pluginID, pane: originalPane, requestID: requestID),
                            (try? context.validate(pluginID: session.pluginID, paneID: command.paneId, pane: winManager.paneStates[command.paneId])) != nil {
                            winManager.applyState(
                                pluginID: session.pluginID,
                                sessionID: originalPane.claudeSessionID ?? command.paneId,
                                state: .working,
                                tmuxPane: command.paneId,
                                projectPath: nil
                            )
                        }
                    }
                    await connectionManager?.pushSessionStateToAll()
                    // Auto-approving an open permission above clears its attention
                    // without a notification — bring the iOS badge down with it.
                    if let badge = winManager.pendingCountDecrease() {
                        await connectionManager?.broadcastBadgeUpdate(badge: badge)
                    }
                    return .success(for: command.id)
                }

                // Handle mark session as handled
                if case let .markHandled(completion) = command.command {
                    let wasNeeding = winManager.paneStates[command.paneId]?.agentSession?.needsAttention == true
                    guard winManager.markRoomHandled(paneId: command.paneId, expectedWorkspacePane: command.expectedWorkspacePane, completion: completion) else {
                        if completion.completedAttentionOnly == true {
                            return .success(for: command.id)
                        }
                        return .failure(for: command.id, error: "The terminal changed. Select the restored terminal and try again.")
                    }
                    if wasNeeding {
                        await connectionManager?.pushSessionStateToAll()
                        // Route through the shared high-water mark so this clear
                        // and the agent-driven ones in `handlePluginState` don't
                        // double-push the same badge.
                        if let badge = winManager.pendingCountDecrease() {
                            await connectionManager?.broadcastBadgeUpdate(badge: badge)
                        }
                    }
                    return .success(for: command.id)
                }

                // Rename the real tmux session, then refresh every host-side
                // cache before publishing the replacement name to viewers.
                if case let .renameTmuxSession(spec) = command.command {
                    do {
                        try await tmux.renameSession(from: spec.sessionName, to: spec.newName, expectedWorkspacePane: command.expectedWorkspacePane)
                        let allPanes = await tmux.refreshPanes()
                        if let renamedID = allPanes.first(where: { $0.sessionName == spec.newName })?.workspaceIdentity?.sessionID {
                            self?.archivedAgents.updateRoomName(spec.newName, for: renamedID)
                        }
                        self?.agentBrowser.updateBrowserRoutes(allPanes)
                        self?.hostFileTabs.updateRoutes(allPanes)
                        self?.agentSimulator.updateSimulatorRoutes(allPanes)
                        winManager.updatePaneStates(from: allPanes)
                        await paneStreaming.updateMonitoring(panes: allPanes)
                        await connectionManager?.pushSessionStateToAll()
                        return .success(for: command.id)
                    } catch {
                        return .failure(for: command.id, error: error.localizedDescription)
                    }
                }

                // Handle session description (applied to every pane in the session)
                // pushSessionStateToAll() runs via onSessionMetadataChanged, not here.
                if case let .setSessionDescription(spec) = command.command {
                    do {
                        try await winManager.setSessionDescription(spec.description, for: spec.sessionName, expectedWorkspacePane: command.expectedWorkspacePane)
                        return .success(for: command.id)
                    } catch {
                        return .failure(for: command.id, error: error.localizedDescription)
                    }
                }

                // Handle session color (applied to every pane in the session).
                // pushSessionStateToAll() runs via onSessionMetadataChanged, not here.
                if case let .setSessionColor(spec) = command.command {
                    do {
                        try await winManager.setSessionColor(spec.color, for: spec.sessionName, expectedWorkspacePane: command.expectedWorkspacePane)
                        return .success(for: command.id)
                    } catch {
                        return .failure(for: command.id, error: error.localizedDescription)
                    }
                }

                // Handle session emoji (applied to every pane in the session).
                // pushSessionStateToAll() runs via onSessionMetadataChanged, not here.
                if case let .setSessionEmoji(spec) = command.command {
                    do {
                        try await winManager.setSessionEmoji(spec.emoji, for: spec.sessionName, expectedWorkspacePane: command.expectedWorkspacePane)
                        return .success(for: command.id)
                    } catch {
                        return .failure(for: command.id, error: error.localizedDescription)
                    }
                }

                // Handle session pinning (tmux `@ctrlx-pinned` and/or resource-only rooms).
                if case let .setSessionPinned(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host unavailable.") }
                    do {
                        try await self.setRoomPinned(
                            spec.pinned,
                            for: spec.sessionName,
                            expectedWorkspacePane: command.expectedWorkspacePane,
                            resourceSessionID: spec.resourceSessionID
                        )
                        return .success(for: command.id)
                    } catch {
                        return .failure(for: command.id, error: error.localizedDescription)
                    }
                }

                // Handle manual session-state override (applied to every pane in
                // the session, cleared by later plugin activity — issue #695).
                // pushSessionStateToAll() runs via onSessionMetadataChanged, not here.
                if case let .setSessionState(spec) = command.command {
                    guard winManager.setCLISessionState(spec.state, forSession: spec.sessionName, expectedWorkspacePane: command.expectedWorkspacePane) else {
                        return .failure(for: command.id, error: "The room changed. Select the restored room and try again.")
                    }
                    // A pin that lowers the pending count (pin-to-Idle, unpin)
                    // has no notification — carry the iOS badge down with it.
                    if let badge = winManager.pendingCountDecrease() {
                        await connectionManager?.broadcastBadgeUpdate(badge: badge)
                    }
                    return .success(for: command.id)
                }

                // Handle window reorder, then publish one refreshed snapshot
                // so every viewer sees the new stable-id order.
                if case let .moveTmuxWindows(spec) = command.command {
                    do {
                        try await tmux.moveWindows(in: spec.sessionName, to: spec.windowIds, expectedWorkspacePane: command.expectedWorkspacePane)
                        let allPanes = await tmux.refreshPanes()
                        winManager.updatePaneStates(from: allPanes)
                        await connectionManager?.pushSessionStateToAll()
                        return .success(for: command.id)
                    } catch {
                        return .failure(for: command.id, error: error.localizedDescription)
                    }
                }

                // Handle window rename — pushes updated state so connected
                // viewers see the new tab name. Secondary Agent session sync is
                // decoupled and returned as structured non-blocking feedback.
                if case let .setWindowName(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host is shutting down.") }
                    do {
                        let feedback = try await renameTerminalWindow(
                            spec.windowId,
                            name: spec.name,
                            expectedWorkspacePane: command.expectedWorkspacePane,
                            expectedAgentTarget: spec.expectedAgentTarget
                        )
                        return CommandResponseMessage(
                            commandId: command.id,
                            success: true,
                            agentSessionRenameWarning: feedback?.legacyWarning,
                            agentSessionRenameFeedback: feedback
                        )
                    } catch {
                        return .failure(for: command.id, error: error.localizedDescription)
                    }
                }

                // Pure-sync manual retry: never renames the tmux window again.
                if case let .syncAgentSessionTitle(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host is shutting down.") }
                    let feedback = await syncAgentSessionTitle(spec, expectedWorkspacePane: command.expectedWorkspacePane)
                    return CommandResponseMessage(
                        commandId: command.id,
                        success: true,
                        agentSessionRenameWarning: feedback.legacyWarning,
                        agentSessionRenameFeedback: feedback
                    )
                }

                // Handle split pane (needs state refresh after split)
                if case .splitTmuxPane = command.command {
                    let response = await executor.execute(command)
                    if response.success {
                        let allPanes = await tmux.refreshPanes()
                        winManager.updatePaneStates(from: allPanes)
                        await connectionManager?.pushSessionStateToAll()
                    }
                    return response
                }

                // Handle select pane (needs state refresh to update active pane)
                // Note: no pushSessionStateToAll — active pane is host-local state,
                // iOS viewers don't render it, so pushing would just add chatter.
                if case .selectTmuxPane = command.command {
                    let response = await executor.execute(command)
                    if response.success {
                        let allPanes = await tmux.refreshPanes()
                        winManager.updatePaneStates(from: allPanes)
                    }
                    return response
                }

                // Handle select window (switch to a tmux window)
                if case .selectTmuxWindow = command.command {
                    let response = await executor.execute(command)
                    if response.success {
                        let allPanes = await tmux.refreshPanes()
                        winManager.updatePaneStates(from: allPanes)
                    }
                    return response
                }

                // Handle select session / room (remote CLI select-room, R03)
                if case let .selectTmuxSession(spec) = command.command {
                    return await Self.handleSelectSession(
                        command: command,
                        spec: spec,
                        tmuxService: tmux,
                        windowManager: winManager,
                        onSelected: { [weak self] sessionName, identity in
                            self?.recordRoomUserInteraction(sessionName: sessionName, sessionID: identity.sessionID)
                            self?.revealLocalRoom(sessionName, identity: identity)
                        }
                    )
                }

                // Handle bounded remote pane capture (remote CLI capture-pane, R03)
                if case let .captureTmuxPane(spec) = command.command {
                    do {
                        let targetPane = command.paneId
                        guard !targetPane.isEmpty else {
                            return .failure(for: command.id, error: "Pane ID is required.")
                        }
                        if let expected = command.expectedWorkspacePane {
                            let captured = try await tmux.captureWorkspacePane(target: targetPane)
                            guard expected.isSamePane(as: captured.identity) else {
                                return .failure(for: command.id, error: "The pane changed. Refresh and try again.")
                            }
                        }
                        let rawText = try await tmux.capturePaneText(targetPane, scrollback: spec.scrollback)
                        let limit = min(max(1_024, spec.maximumBytes ?? CaptureTmuxPane.defaultMaximumBytes), CaptureTmuxPane.defaultMaximumBytes)
                        let utf8 = rawText.utf8
                        let finalText: String
                        let truncated: Bool
                        if utf8.count > limit {
                            // Keep the most recent tail without splitting UTF-8 scalars.
                            var start = utf8.index(utf8.endIndex, offsetBy: -limit)
                            while start < utf8.endIndex, String.Index(start, within: rawText) == nil {
                                start = utf8.index(after: start)
                            }
                            finalText = String(rawText[start...])
                            truncated = true
                        } else {
                            finalText = rawText
                            truncated = false
                        }
                        return CommandResponseMessage(
                            commandId: command.id,
                            success: true,
                            paneId: targetPane,
                            capturedText: finalText,
                            capturedTruncated: truncated
                        )
                    } catch {
                        return .failure(for: command.id, error: error.localizedDescription)
                    }
                }

                // Handle create window (new window in existing session)
                if case let .prepareAgentFork(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host is shutting down.") }
                    do {
                        let preparation = try await prepareAgentFork(
                            spec.source,
                            expectedWorkspacePane: command.expectedWorkspacePane,
                            includeHandoffPreview: spec.includeHandoffPreview ?? true,
                            awaitModelCatalog: spec.awaitModelCatalog ?? true
                        )
                        return CommandResponseMessage(commandId: command.id, success: true, forkPreparation: preparation)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .forkAgentSession(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host is shutting down.") }
                    do {
                        let (paneID, receipt) = try await forkAgentSessionResult(spec, expectedWorkspacePane: command.expectedWorkspacePane)
                        let expectedServerID = receipt?.serverID ?? spec.source.workspaceIdentity?.serverID
                        let captured = try? await tmux.captureWorkspacePane(target: paneID, expectedServerID: expectedServerID)
                        let validCaptured = captured.flatMap { captured in
                            (expectedServerID == nil || captured.identity.serverID == expectedServerID)
                                && (receipt == nil || captured.info.sessionName == receipt?.sessionName)
                                ? captured
                                : nil
                        }
                        let hostID = workspaceRecovery?.hostID
                        let resolvedServerID = receipt?.serverID ?? validCaptured?.identity.serverID
                        let resolvedSessionName = receipt?.sessionName ?? validCaptured?.info.sessionName
                        return CommandResponseMessage(
                            commandId: command.id,
                            success: true,
                            paneId: paneID,
                            sessionName: resolvedSessionName,
                            createdPaneScope: hostID.flatMap { id in
                                resolvedServerID.map { .init(hostID: id, serverID: $0) }
                            }
                        )
                    } catch let error as WorktreeVaultLaunchError {
                        return .failure(for: command.id, error: "[\(error.vaultError.errorCode)] \(error.localizedDescription)")
                    } catch let error as VaultError {
                        return .failure(for: command.id, error: "[\(error.errorCode)] \(error.localizedDescription)")
                    } catch {
                        return .failure(for: command.id, error: error.localizedDescription)
                    }
                }
                if case let .retryAgentHandoffDelivery(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host is shutting down.") }
                    do { return try .success(for: command.id, paneId: await retryAgentHandoffDelivery(spec, expectedWorkspacePane: command.expectedWorkspacePane)) }
                    catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .restartAgentSession(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host is shutting down.") }
                    do {
                        try await restartAgentSession(spec, expectedWorkspacePane: command.expectedWorkspacePane)
                        return .success(for: command.id, paneId: spec.source.paneID)
                    } catch let error as VaultError {
                        return .failure(for: command.id, error: "[\(error.errorCode)] \(error.localizedDescription)")
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .recoverWorkspacePane(spec) = command.command {
                    guard let recovery = self?.workspaceRecovery else {
                        return .failure(for: command.id, error: "Workspace recovery is unavailable on this Host.")
                    }
                    do {
                        try await recovery.recoverPane(spec, expectedPane: command.expectedWorkspacePane)
                        return .success(for: command.id, paneId: spec.paneID)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }
                if case let .createTmuxWindow(spec) = command.command {
                    let effectivePlugin = TmuxWindowCreation.effectiveLaunchPluginID(for: spec)
                    let resolveShortcuts: (@MainActor (String?) -> AgentModelShortcuts?)? = effectivePlugin.map { pluginID in
                        { @MainActor [weak self] resolvedProviderID in
                            self?.newAgentModelShortcuts(
                                pluginID: pluginID,
                                providerID: resolvedProviderID ?? spec.providerID,
                                workingDirectory: spec.workingDirectory
                            )
                        }
                    }
                    return await Self.handleCreateWindow(
                        command: command,
                        spec: spec,
                        core: effectivePlugin.flatMap { self?.pluginRegistry?.core($0) },
                        modelShortcutDefaults: resolveShortcuts,
                        modelPreferences: self?.agentModelPreferences,
                        hostID: self?.workspaceRecovery?.hostID,
                        tmuxService: tmux,
                        windowManager: winManager,
                        connectionManager: connectionManager
                    )
                }

                // Handle check running processes (for remote close confirmation)
                if case let .checkRunningProcesses(spec) = command.command {
                    return await Self.handleCheckRunningProcesses(
                        command: command,
                        spec: spec,
                        tmuxService: tmux
                    )
                }

                // Handle kill window
                if case let .killTmuxWindow(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host is shutting down.") }
                    return await handleKillWindow(command: command, spec: spec)
                }

                // Handle kill session
                if case let .killTmuxSession(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host is shutting down.") }
                    return await handleKillSession(command: command, spec: spec)
                }
                if case let .closeTerminalTab(spec) = command.command {
                    guard let self else { return .failure(for: command.id, error: "Host is shutting down.") }
                    return await handleCloseTerminalTab(command: command, spec: spec)
                }

                // Handle remote editor submit
                if case let .submitEditorContent(spec) = command.command {
                    do {
                        try editorManager.handleRemoteSubmit(paneId: command.paneId, content: spec.content, expectedSessionID: spec.expectedSessionID)
                        self?.recordRoomUserInteraction(paneID: command.paneId)
                        return .success(for: command.id)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }

                // Handle remote editor cancel
                if case let .cancelEditorSession(spec) = command.command {
                    do {
                        try editorManager.handleRemoteCancel(paneId: command.paneId, expectedSessionID: spec.expectedSessionID)
                        return .success(for: command.id)
                    } catch { return .failure(for: command.id, error: error.localizedDescription) }
                }

                // Handle remote file drop or image paste: save each file into
                // $TMPDIR under a per-drop subdirectory and paste the resolved
                // paths into the target tmux pane via the bracketed-paste
                // buffer. Image pastes ride this flow too — the viewer wraps
                // the clipboard image as a single synthetic `DroppedFile`.
                if case let .sendDroppedFiles(spec) = command.command {
                    let response = await Self.handleSendDroppedFiles(
                        command: command,
                        spec: spec,
                        tmuxService: tmux,
                        currentPane: { winManager.paneStates[$0] }
                    )
                    if response.success {
                        self?.recordRoomUserInteraction(paneID: command.paneId)
                    }
                    return response
                }

                // Regular commands execute on the actor executor
                return await executor.execute(command)
            }

            // Set up session state handler
            connectionManager.onSessionStateRequest = {
                [weak self, weak windowManager, editorManager] in
                guard let windowManager else {
                    return SessionStateMessage(pairId: "", paneStates: [:])
                }
                // A Viewer snapshot is a read path. Periodic/control-event
                // discovery keeps these models current; refreshing and writing
                // them here made every remote read invalidate the Host UI.
                let windowSnapshot = await HostRoomStateSnapshot.capture(
                    windowManager: windowManager,
                    editorManager: editorManager,
                    recovery: self?.workspaceRecovery,
                    tmux: self?.tmuxService
                )
                let paneStates = windowSnapshot.paneStates
                let authoritativePanes = windowSnapshot.authoritativePanes

                // The merged per-plugin project list (the cores own scanning now).
                let agentProjects = await self?.currentAgentProjects() ?? []

                // Cross-session cost/usage rollup (issue #598). Computed fresh so a
                // viewer connecting or refreshing gets current totals; `nil` when
                // empty, so an older viewer sees no field at all (graceful skew).
                let usageOverview = await self?.currentUsageOverview()
                let sharedTerminalLayouts = await windowManager.sharedTerminalLayoutsForViewers()
                let recoveryHostID = await self?.workspaceRecovery?.hostID
                let workspaceIdentity = HostRoomStateSnapshot.workspaceIdentity(hostID: recoveryHostID, panes: paneStates)
                let unreadCompletedWorkflows = windowSnapshot.unreadCompletedWorkflows
                let unreadCompletedWorkflowWatermark = windowSnapshot.unreadCompletedWorkflowWatermark

                // Open response forms ride `AgentSession.state` in `paneStates`, so a
                // viewer connecting after a form opened still renders it from the
                // snapshot — no separate form field is needed.
                // Note: pairId in SessionStateMessage is per-connection, will be set by individual connections
                return SessionStateMessage(
                    pairId: "",
                    paneStates: paneStates,
                    agentProjects: agentProjects,
                    homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
                    usageOverview: usageOverview,
                    // Viewers without their own sort preference (iOS) order
                    // this host's sessions with the host's mode.
                    sidebarSortMode: await self?.settings.sidebarSortMode.rawValue,
                    sharedTerminalLayouts: sharedTerminalLayouts,
                    worktreeRepositories: await windowManager.worktreeRepositories,
                    supportsDirectoryBrowsing: true,
                    supportsDirectoryCreation: true,
                    supportsSessionWorktrees: true,
                    supportsSessionPinning: true,
                    supportsAgentWindowLaunch: true,
                    supportsAgentFork: true,
                    supportsAgentForkInheritance: true,
                    supportsAgentHandoff: true,
                    supportsSameAgentContextFork: true,
                    supportsAgentForkModelCustomization: true,
                    agentForkModelCustomizationPluginIDs: ["codex", "claude-code", "antigravity"],
                    supportsAgentRestart: true,
                    supportsAgentLogout: true,
                    supportsAgentForkDirectory: true,
                    supportsTerminalPaste: true,
                    supportsCodexQuestionAcknowledgement: true,
                    supportsTerminalFit: true,
                    supportsPaneSplitSizing: true,
                    supportsFileBrowsing: true,
                    supportsFileDownloads: true,
                    fileDownloadChunkBytes: FileBrowserLimits.largeDownloadChunkBytes,
                    fileRequestConcurrencyLimit: FileBrowserLimits.expandedConcurrentRequests,
                    supportsFileUploads: true,
                    supportsMarkdownEditing: true,
                    supportsRepositoryFileLinks: true,
                    supportsWorkspaceClipboard: true,
                    supportsBrowserAudio: await self?.agentBrowser.supportsBrowserAudio,
                    supportsBrowserSharing: await self?.agentBrowser.supportsBrowserSharing,
                    supportsBrowserBookmarks: true,
                    supportsBrowserExtensions: await self?.agentBrowser.supportsBrowserExtensions,
                    supportsPaneBrowser: await self?.agentBrowser.supportsBrowserSharing,
                    supportsBrowserStalePointerCleanup: true,
                    supportsAgentImageInput: true,
                    browserTabs: await self?.agentBrowser.sharedBrowserTabs.filter { $0.resourceSessionID == nil },
                    supportsSimulatorViewing: await self?.agentSimulator.supportsSimulatorViewing,
                    supportsPaneSimulator: await self?.agentSimulator.supportsSimulatorViewing,
                    supportsPaneSimulatorCreation: await self?.agentSimulator.supportsSimulatorViewing,
                    supportsSimulatorClosing: await self?.agentSimulator.supportsSimulatorViewing,
                    supportsAgentHookTrust: true,
                    supportsAgentModelControls: true,
                    agentControlProtocolVersion: AgentControlWire.protocolVersion,
                    agentModelShortcuts: workspaceIdentity == nil ? nil : await self?.agentModelPreferences.shared(identities: paneStates.values.compactMap(\.workspaceIdentity)),
                    supportsDashboard: true,
                    agentWorkflowVersion: AgentWorkflowWire.version,
                    agentScheduleVersion: AgentScheduleWire.version,
                    orbieChatVersion: OrbieChatWire.version,
                    agentChatVersion: AgentChatWire.version,
                    orbieChatTargets: await self?.orbieChatTargets,
                    workflowAgentPluginIDs: await self?.workflowAgentPluginIDs(),
                    simulatorTabs: await self?.agentSimulator.sharedSimulatorTabs.filter { $0.resourceSessionID == nil },
                    supportsPaneFiles: true, fileTabs: await self?.hostFileTabs.tabs.filter { $0.resourceSessionID == nil },
                    workspaceIdentity: workspaceIdentity,
                    hasAuthoritativePaneSnapshot: authoritativePanes,
                    supportsWorkspaceInputIdentity: recoveryHostID != nil,
                    supportsTerminalStreamIdentity: true,
                    supportsGuardedTerminalTabClose: true,
                    supportsConditionalMarkHandled: true,
                    supportsCtrlXAppUpdate: await self?.ctrlXAppUpdateService.isConfigured == true,
                    supportsCtrlXAppUpdateCheck: await self?.ctrlXAppUpdateService.isConfigured == true,
                    ctrlXAppUpdate: await self?.ctrlXAppUpdateService.state,
                    independentResources: await self?.independentResourceCatalog,
                    supportsResourceAuthorization: await self?.agentBrowser.supportsResourceGrants,
                    supportsResourceRoomAttribution: true,
                    agentTabMoves: authoritativePanes ? await self?.agentTabMoveCatalog : nil,
                    sessionTabLayouts: await self?.sharedSessionTabLayouts,
                    roomNotesRevision: await self?.agentNotes.revision,
                    supportsRoomNoteImages: true,
                    supportsRoomNoteCompletion: true,
                    supportsRoomNoteStatus: true,
                    supportsRoomNoteDates: true,
                    supportsRoomNotePinning: true,
                    supportsRoomNoteSync: true,
                    supportsRoomNoteCatalog: true,
                    supportsRemotePaneCapture: true,
                    supportsRemoteSessionSelect: true,
                    supportsSessionCreateIfMissing: true,
                    supportsExtendedRemoteLaunch: true,
                    supportsRepositoryFileQuery: true,
                    supportsFileTabInitialDirectory: true,
                    supportsWorkflowStartAttachmentMerge: true,
                    supportsWorkflowStartNotify: true,
                    supportsAcknowledgeCompletedWorkflows: true,
                    supportsWorkflowDirectoryGuard: true,
                    supportsArchivedAgents: true,
                    archivedAgentsRevision: await self?.archivedAgents.revision,
                    supportsWorkspaceRooms: true,
                    workspaceRoomsRevision: await self?.hostWorkspaceRoomsRevision(),
                    roomWorkflowProtocolVersion: AgentWorkflowWire.roomWorkflowVersion,
                    supportsRemoteWorkflowModels: true,
                    supportsWorkflowEnhancements: true,
                    supportsWorkflowAcceptance: true,
                    supportsRequiredStartRoomID: true,
                    supportsPresetMaxRounds: true
                ).fittingUnreadCompletedWorkflows(unreadCompletedWorkflows, watermark: unreadCompletedWorkflowWatermark)
            }

            // Set up partner key handler to persist keys to settings
            connectionManager.onPartnerKeyReceived = { [weak self] deviceId, publicKey, publicKeyId in
                self?.pairingManager?.updatePartnerPublicKey(
                    deviceId: deviceId,
                    publicKey: publicKey,
                    publicKeyId: publicKeyId
                )
                await self?.connectedViewerManager?.refreshEgressAuthorization(for: deviceId)
            }

            // Persist viewer device name updates received over the WebSocket so
            // renaming the iOS device propagates to the macOS settings UI.
            connectionManager.onPartnerDeviceNameReceived = { [weak self] pairId, deviceName in
                self?.pairingManager?.updateViewerDeviceName(
                    pairId: pairId,
                    deviceName: deviceName
                )
            }

            // Handle unpair notifications from viewers
            connectionManager.onUnpaired = { [weak self] pairId in
                guard let self else { return }
                self.logger.info("Viewer unpaired remotely", metadata: ["pairId": "\(pairId)"])
                self.settings.removePairing(id: pairId)
                try? await self.agentWorkflowDelegatedStore?.revokeCoordinator(pairID: pairId)
                await self.hostEgressGateway.resetViewer(viewerID: pairId)
            }

            connectionManager.onRoomsChanged = { [weak self] revision in
                self?.workspaceRoomStore.handleRevisionHint(revision, fromPairID: nil)
            }

            Self.wirePaneRefresh(tmuxService: tmuxService, windowManager: windowManager, agentSimulator: agentSimulator, files: hostFileTabs, browser: agentBrowser, editors: editorSessionManager, updateResources: { [weak self] panes in
                self?.updateResourceRooms(panes)
            }) { [weak connectionManager] in
                await connectionManager?.pushSessionStateToAll()
            }

            // Push session state when session metadata (description, color,
            // emoji, pinned) changes locally.
            windowManager.onSessionMetadataChanged = { [weak connectionManager] in
                await connectionManager?.pushSessionStateToAll()
            }

            // Wake remote Viewers when a real user interaction updates room recency.
            connectionManager.onWillBuildSessionState = { [weak windowManager] in
                windowManager?.sessionActivityRevision ?? 0
            }
            connectionManager.onDidBroadcastSessionState = { [weak windowManager] revision in
                windowManager?.recordSessionStateBroadcast(coveringRevision: revision)
            }
            connectionManager.onFileUploadFinished = { [weak self] paneID, resourceSessionID in
                self?.recordFileBrowserUserInteraction(paneID: paneID, resourceSessionID: resourceSessionID)
            }
            windowManager.onSessionActivityWakeup = { [weak connectionManager] in
                connectionManager?.enqueueSessionStateBroadcast()
            }

            // Cold-start layout hydration is asynchronous and can finish after
            // a Viewer has already received its first snapshot. Publish the new
            // per-session authority immediately so the Viewer can render it and
            // only then become eligible to request layout changes.
            windowManager.onSharedTerminalLayoutInitialized = { [weak connectionManager] in
                await connectionManager?.pushSessionStateToAll()
            }

            // A pruned pane can lower the pending count (killing a pinned
            // terminal-only session has no SessionEnd hook) — carry the iOS
            // badge down with it. Decrease-only and deduplicated by the
            // shared high-water mark, so quiet refreshes are free.
            windowManager.onPaneStatesPruned = { [weak self] in
                await self?.refreshWorkflowPresentation()
                await self?.broadcastBadgeDecreaseIfNeeded()
            }

            windowManager.onClosedPanesPruned = { [weak self] closedPanes, prunedWindowIDs in
                await self?.pruneClosedPaneCaches(closedPanes: closedPanes, prunedWindowIDs: prunedWindowIDs)
            }

            // Process reconciliation is intentionally quiet when nothing
            // changed. A real classification change affects the full viewer
            // snapshot and potentially the iOS badge.
            windowManager.onAgentProcessReconciliationChanged = {
                [weak self, weak connectionManager] in
                await self?.reconcileWorkflowApprovalNotifications()
                await connectionManager?.pushSessionStateToAll()
                await self?.broadcastBadgeDecreaseIfNeeded()
                self?.agentTabAutoTitleCoordinator?.sweepEligibleWindows()
            }

            windowManager.onPeriodicAgentReconciliationTick = { [weak self] in
                self?.agentTabAutoTitleCoordinator?.sweepEligibleWindows()
            }
        }

        package static func wirePaneRefresh(
            tmuxService: TmuxService,
            windowManager: MirrorWindowManager,
            agentSimulator: AgentSimulatorService,
            files: HostFileTabService? = nil,
            browser: AgentBrowserService? = nil,
            editors: EditorSessionManager? = nil,
            updateResources: @escaping @MainActor ([PaneInfo]) -> Void = { _ in },
            pushSessionState: @escaping @MainActor @Sendable () async -> Void
        ) {
            tmuxService.setPanesChangedHandler { @MainActor [weak tmuxService, weak windowManager, weak agentSimulator, weak files, weak browser, weak editors] in
                // External renames may only reach periodic discovery, without a layout event.
                if let tmuxService {
                    // Publish from this discovery result, not a UI observer or
                    // periodic caller that may resume after the broadcast.
                    updateResources(tmuxService.panes)
                    editors?.reconcilePaneIdentities()
                    windowManager?.updatePaneStates(from: tmuxService.panes, observedAt: tmuxService.lastRefreshStartedAt)
                    agentSimulator?.updateSimulatorRoutes(tmuxService.panes)
                    files?.updateRoutes(tmuxService.panes)
                    browser?.updateBrowserRoutes(tmuxService.panes)
                }
                await pushSessionState()
            }
        }

        public func startSleepPrevention() {
            guard settings.onPreventIdleSleepChanged == nil else { return }
            let setEnabled = sleepPreventionService.setEnabled
            settings.onPreventIdleSleepChanged = setEnabled
            setEnabled(settings.preventIdleSleep)
        }

        package func stopSleepPrevention() {
            guard let setEnabled = settings.onPreventIdleSleepChanged else { return }
            settings.onPreventIdleSleepChanged = nil
            setEnabled(false)
        }

        /// Starts observing system wake notifications to trigger immediate reconnection.
        ///
        /// When the host wakes from sleep, network connections are often stale or broken.
        /// This triggers an immediate reconnection attempt instead of waiting for the
        /// next scheduled retry.
        private func startWakeObserver() {
            wakeObserverTask = Task { [weak self] in
                let notifications = NotificationCenter.default.notifications(
                    named: NSWorkspace.didWakeNotification
                )
                for await _ in notifications {
                    guard !Task.isCancelled else { break }
                    await self?.connectedViewerManager?.reconnectAllImmediately()
                    await self?.viewerConnectionManager?.reconnectAllImmediately()
                    await self?.agentScheduleService?.evaluateDueSchedules()
                }
            }
            agentScheduleWakeObserverTask?.cancel()
            agentScheduleWakeObserverTask = Task { [weak self] in
                let notifications = NSWorkspace.shared.notificationCenter.notifications(
                    named: NSWorkspace.didWakeNotification
                )
                for await _ in notifications {
                    guard !Task.isCancelled else { break }
                    await self?.connectedViewerManager?.reconnectAllImmediately()
                    await self?.viewerConnectionManager?.reconnectAllImmediately()
                    await self?.agentScheduleService?.evaluateDueSchedules()
                }
            }
        }

        /// E2E only: observe `com.jicezeng.ctrlx.e2e.reconnectViewers`, posted by
        /// `TestAccessibilityServer` after a test-driven version-override change.
        /// Forwards to the host-role connection manager so the host can rejoin
        /// the relay after `handleVersionMismatch` closed its WebSocket.
        ///
        /// Viewer-role retry now goes through the explicit Retry affordance on
        /// the version-mismatch row UI; scenarios drive that instead of relying
        /// on this listener.
        private func startE2EReconnectObserver() {
            e2eReconnectObserverTask = Task { [weak self] in
                let notifications = NotificationCenter.default.notifications(
                    named: .init("com.jicezeng.ctrlx.e2e.reconnectViewers")
                )
                for await _ in notifications {
                    guard !Task.isCancelled else { break }
                    await self?.connectedViewerManager?.enableReconnectAndRetryAll()
                }
            }
        }

        /// Wires the notification tap handler on the delegate directly.
        /// Reveals the owning native window for local and remote panes.
        private func setupNotificationTapHandler() {
            ForegroundNotificationDelegate.install()
            ForegroundNotificationDelegate.shared.onTapped = { [weak self] agentID, hostId, orbiter in
                self?.openAgentNotification(agentID, pairID: hostId, orbiter: orbiter)
            }

            ForegroundNotificationDelegate.shared.onWorkflowTapped = { [weak self] target, pairID in
                guard let self else { return }
                if let pairID, !settings.pairedHosts.contains(where: { $0.id == pairID }) {
                    showUnavailableNotificationTarget(hostID: pairID)
                    return
                }
                let route = pairID ?? "local"
                openMainWorkflows(
                    path: [.host(route), .run(route: route, hostID: target.hostID, id: target.runID)],
                    source: .externalNotification
                )
            }

            ForegroundNotificationDelegate.shared.onScheduleTapped = { [weak self] target, pairID in
                guard let self else { return }
                if let pairID, !settings.pairedHosts.contains(where: { $0.id == pairID }) {
                    showUnavailableNotificationTarget(hostID: pairID)
                    return
                }
                let route = pairID ?? "local"
                openMainWorkflows(
                    path: [.host(route), .schedule(route: route, hostID: target.hostID, id: target.scheduleID)],
                    source: .externalNotification
                )
            }

            // Trial-expiry alerts open the shared Relay authorization settings.
            ForegroundNotificationDelegate.shared.onLicenseAlertTapped = { [weak self] in
                guard let self else { return }
                self.settings.selectedSettingsTab = .relay
                NSApp.setActivationPolicy(.regular)
                self.openSettingsAction?()
                bringCtrlxAppToFront()
            }
        }

        /// Starts (or restarts) the 30-minute trial-expiry monitoring loop:
        /// refresh license status, then fire any pending 48h/24h alerts.
        private func startLicenseMonitoring() {
            licenseMonitorTask?.cancel()
            licenseMonitorTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.licenseManager.refreshStatus()
                    self?.licenseManager.checkTrialAlerts()
                    // Self-hosted relays report `.notRequired` — a stable verdict with
                    // no trial/expiry to track. Back off to a long interval there rather
                    // than polling every 30 min for the app's lifetime, while still
                    // eventually noticing if the relay starts requiring a license (URL
                    // switched to the hosted relay, or licensing enabled server-side).
                    // This loop isn't restarted on a URL change, so we widen rather than
                    // stop outright.
                    let interval: Duration = self?.licenseManager.status?.state == .notRequired
                        ? .seconds(6 * 3_600)
                        : .seconds(1_800)
                    try? await Task.sleep(for: interval)
                    if self == nil {
                        break
                    }
                }
            }
        }

        /// Shared by notification taps and the CLI `select-session` command.
        package func revealLocalPane(_ paneId: String) {
            revealPane(.local(paneId: paneId))
        }

        /// Remote notifications and CLI remote `select-room` resolve panes within their originating Host.
        package func revealRemotePane(hostId: String, paneId: String) {
            let hostName = settings.getHostPairing(id: hostId)?.displayName ?? hostId
            revealPane(.remote(hostId: hostId, hostName: hostName, paneId: paneId))
        }

        package func resolveNotificationSelection(_ selection: PendingMenuBarSelection) -> PendingMenuBarSelection? {
            guard case let .agent(id, pairID) = selection else { return selection }
            if let pairID {
                guard let route = remoteRoomStore?.workspaceCatalogsByHost[pairID]?.resolve(agentID: id, pairID: pairID).value else { return nil }
                return .remote(hostId: pairID, hostName: settings.getHostPairing(id: pairID)?.displayName ?? pairID, paneId: route.paneID)
            }
            guard
                id.hostID == workspaceRecovery?.hostID,
                let pane = id.resolve(in: Array(windowManager.paneStates.values), identity: { self.agentID(forPane: $0.paneId) }).value else { return nil }
            return .local(paneId: pane.paneId)
        }

        package var orbieChatTargets: [OrbieChatTarget] {
            HostRoomStateSnapshot.orbieChatTargets(orbie: orbie?.record, orbiters: orbiters?.agents ?? [])
        }

        package func openAgentNotification(_ agentID: AgentID?, pairID: String?, orbiter: OrbiterNotificationTarget? = nil) {
            if let orbiter {
                let valid: Bool = if let pairID {
                    remoteRoomStore?.workspaceCatalogsByHost[pairID]?.orbieConversation(orbiter: orbiter, pairID: pairID) != nil
                } else {
                    orbiters?.index?.hostID == orbiter.hostID && orbiters?.record(forChatID: orbiter.conversationID)?.bot?.id == orbiter.botID
                }
                guard valid else {
                    showUnavailableNotificationTarget(hostID: pairID)
                    return
                }
                openChatNotification(orbiter.conversationID, hostID: orbiter.hostID, pairID: pairID)
                return
            }
            guard let agentID else {
                showUnavailableNotificationTarget(hostID: pairID)
                return
            }
            let conversation: String? = if let pairID {
                remoteRoomStore?.workspaceCatalogsByHost[pairID]?.orbieConversation(agentID: agentID, pairID: pairID)
            } else {
                agentID.resolve(in: orbieChatTargets, identity: { $0.agentID }).value?.conversationID
            }
            guard let conversation else {
                revealPane(.agent(agentID, pairID: pairID))
                return
            }
            guard pairID != nil || agentID.hostID == agentRuntimeCatalog?.hostID else {
                showUnavailableNotificationTarget(hostID: pairID)
                return
            }
            openChatNotification(conversation, hostID: agentID.hostID, pairID: pairID)
        }

        private func openChatNotification(_ conversation: String, hostID: UUID, pairID: String?) {
            paneActivationTask?.cancel()
            pendingMenuBarSelection = nil
            workbenchHooks.clearMainPendingPaneSelection()
            if let pairID {
                remoteOrbieChat = .init(pairID: pairID, conversationID: conversation, hostID: hostID)
                orbiePanel.showHost(
                    pairID,
                    conversationID: conversation == OrbieChatWire.mainConversation ? nil : conversation,
                    expectedHostUUID: hostID
                )
            } else {
                orbiePanel.showConversation(conversation == OrbieChatWire.mainConversation ? nil : conversation)
            }
        }

        package func revealAgentTab(_ agentID: AgentID, pairID: String?) {
            revealPane(.agent(agentID, pairID: pairID))
        }

        private func showUnavailableNotificationTarget(hostID: String?) {
            pendingMenuBarSelection = nil
            let host = hostID.flatMap { settings.getHostPairing(id: $0)?.displayName } ?? "this Mac"
            notificationNavigationIssue = "This notification's Agent is unavailable on \(host). Choose its tab from the room list."
            NSApp.setActivationPolicy(.regular)
            NotificationCenter.default.post(name: .openPanesWindow, object: nil)
            forceActivate(workspaceID: nil)
        }

        private func revealPane(_ selection: PendingMenuBarSelection) {
            paneActivationTask?.cancel()
            pendingMenuBarSelection = nil
            workbenchHooks.clearMainPendingPaneSelection()
            NSApp.setActivationPolicy(.regular)
            guard let resolved = resolveNotificationSelection(selection) else {
                if case let .agent(_, hostID) = selection {
                    showUnavailableNotificationTarget(hostID: hostID)
                }
                return
            }
            let workspaceID = workbenchHooks.revealNotificationSelection(
                resolved, tmuxService.panes, remoteRoomStore
            ) {
                pendingMenuBarSelection = selection
                NotificationCenter.default.post(name: .openPanesWindow, object: nil)
            }
            forceActivate(workspaceID: workspaceID)
        }

        /// Reveals a local tmux session by resolving its active window's active
        /// pane and revealing that. No-ops if the session isn't currently
        /// tracked (e.g. it was closed between the request and now). Used by the
        /// CLI `select-session` command, which targets a session by name.
        @MainActor
        private func revealLocalRoom(_ sessionName: String, identity: WorkspacePaneIdentity) {
            guard
                let pane = tmuxService.sessions
                    .first(where: { $0.sessionName == sessionName })?
                    .activeWindow?.activePane,
                pane.workspaceIdentity?.serverID == identity.serverID,
                pane.workspaceIdentity?.sessionID == identity.sessionID else { return }
            revealLocalPane(pane.paneId)
        }

        /// Force-activates the app from a non-interactive context (e.g., notification tap).
        /// Retries activation multiple times to overcome macOS focus-stealing prevention.
        private func forceActivate(workspaceID: UUID?) {
            paneActivationTask = Task { @MainActor [weak self] in
                for delay in [100, 300, 500] {
                    do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    if let workspaceID, !workbenchHooks.hasDetachedWorkspace(workspaceID) {
                        return
                    }
                    workbenchHooks.focusNativeWindow(workspaceID) {
                        NSApp.activate(ignoringOtherApps: true)
                    }
                }
            }
        }

        deinit {
            wakeObserverTask?.cancel()
            e2eReconnectObserverTask?.cancel()
            paneActivationTask?.cancel()
            licenseMonitorTask?.cancel()
        }

        private static func handleStartStream(
            command: CommandMessage,
            spec: StartTerminalStream,
            viewerId: String,
            streamService: TerminalStreamService
        ) async -> CommandResponseMessage? {
            let paneId = command.paneId
            let paneTarget = paneId

            do {
                try await streamService.startStreaming(
                    paneId: paneId,
                    target: paneTarget,
                    viewerId: viewerId,
                    leaseId: spec.leaseId,
                    expectedWorkspacePane: command.expectedWorkspacePane
                )

                return .success(for: command.id)
            } catch let error as VaultError {
                return .failure(for: command.id, error: "[\(error.errorCode)] \(error.localizedDescription)")
            } catch {
                return .failure(for: command.id, error: error.localizedDescription)
            }
        }

        /// Serializes room creation per canonical tmux session name so concurrent
        /// requests (including `--if-missing --worktree`) do not race to prepare
        /// unused Git worktrees before tmux creates the session (R63).
        @MainActor
        final package class RoomCreationGate {
            private var active: Set<String> = []
            private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

            package func withLock<T>(
                canonicalSessionName: String,
                operation: () async throws -> T
            ) async throws -> T {
                while active.contains(canonicalSessionName) {
                    await withCheckedContinuation { continuation in
                        waiters[canonicalSessionName, default: []].append(continuation)
                    }
                }
                active.insert(canonicalSessionName)
                defer {
                    active.remove(canonicalSessionName)
                    if var queue = waiters[canonicalSessionName], !queue.isEmpty {
                        let next = queue.removeFirst()
                        if queue.isEmpty {
                            waiters.removeValue(forKey: canonicalSessionName)
                        } else {
                            waiters[canonicalSessionName] = queue
                        }
                        next.resume()
                    }
                }
                try Task.checkCancellation()
                return try await operation()
            }
        }

        package struct RoomReuseWorktreeConflictError: LocalizedError {
            package let sessionName: String
            package let branchName: String?

            package var errorDescription: String? {
                let branchInfo = branchName.map { " (branch '\($0)')" } ?? ""
                return "Room '\(sessionName)' already exists and was not opened in the newly created Git worktree\(branchInfo)."
            }
        }

        package struct LocalRoomCreateOutcome: Sendable {
            package let sessionName: String
            package let paneId: String
            package let serverID: String
            package let created: Bool
        }

        package static func createLocalSessionExtended(
            params: [String: JSONValue],
            tmux: TmuxService,
            gate: RoomCreationGate,
            coreForPlugin: @MainActor (String) async -> (any PluginCore)?
        ) async throws -> LocalRoomCreateOutcome {
            let requestedName = params["name"]?.stringValue
            let baseName = requestedName ?? "main"
            let ifMissing = params["if_missing"]?.boolValue == true
            let canonicalName = TmuxService.sanitizedSessionBaseName(baseName)
            let canonicalRequested = requestedName.map(TmuxService.sanitizedSessionBaseName)
            return try await gate.withLock(canonicalSessionName: canonicalName) {
                if ifMissing, let canonical = canonicalRequested, await tmux.sessionExists(named: canonical) {
                    return LocalRoomCreateOutcome(sessionName: canonical, paneId: "", serverID: "", created: false)
                }
                let path = params["path"]?.stringValue
                let explicitPluginID = params["plugin_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let providerID = params["provider_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let requireAgent = params["require_agent"]?.boolValue == true
                let worktree = try Self.parseWorktreeParam(params["worktree"])
                let hasLaunchIntent = (explicitPluginID?.isEmpty == false)
                    || (providerID?.isEmpty == false)
                    || requireAgent
                    || worktree != nil
                if hasLaunchIntent {
                    let pluginID = (explicitPluginID?.isEmpty == false ? explicitPluginID! : AgentLaunchDefaults.pluginID)
                    let core = await coreForPlugin(pluginID)
                    let preparation = try await RoomLaunchPreparation.prepare(
                        path: path ?? FileManager.default.homeDirectoryForCurrentUser.path,
                        pluginID: pluginID,
                        requireAgentLaunch: true,
                        core: core,
                        worktree: worktree,
                        providerID: providerID?.isEmpty == false ? providerID : nil
                    )
                    let vaultLaunch: TmuxService.PreparedVaultLaunch
                    do {
                        vaultLaunch = try await tmux.prepareVaultLaunch(preparation)
                    } catch {
                        throw preparation.worktreeAwareError(error)
                    }
                    do {
                        let agentLaunch = vaultLaunch.agentLaunch
                        let workingDirectory = preparation.workingDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
                        let initialTitle = AgentTabAutoTitle.resolvedInitialWindowTitle(
                            explicitName: nil,
                            worktreeName: worktree?.name,
                            hasWorktree: worktree != nil,
                            launch: preparation.launch,
                            fallbackName: pluginID
                        )
                        let created = try await tmux.createSession(
                            baseName: baseName,
                            width: 200,
                            height: 50,
                            workingDirectory: workingDirectory,
                            runCommand: agentLaunch?.command,
                            launchPayload: agentLaunch?.payload,
                            firstWindowName: initialTitle.name ?? pluginID,
                            firstWindowTitleOrigin: initialTitle.origin,
                            reuseIfExists: ifMissing,
                            promptLaunch: (agentLaunch != nil && preparation.launch != nil)
                                ? .init(pluginID: pluginID, mode: .fresh, directory: workingDirectory)
                                : nil
                        )
                        if created.created {
                            try await vaultLaunch.awaitReady()
                        } else {
                            vaultLaunch.cleanup()
                            if preparation.createdWorktreeDirectory != nil {
                                throw RoomReuseWorktreeConflictError(
                                    sessionName: created.sessionName,
                                    branchName: worktree?.name
                                )
                            }
                        }
                        return LocalRoomCreateOutcome(
                            sessionName: created.sessionName,
                            paneId: created.paneId,
                            serverID: created.serverID,
                            created: created.created
                        )
                    } catch {
                        vaultLaunch.cleanup()
                        if error is VaultError {
                            throw preparation.worktreeAwareError(error)
                        }
                        if preparation.createdWorktreeDirectory != nil {
                            throw AgentForkError(preparation.failureDescription(error))
                        }
                        throw error
                    }
                }
                let workingDirectory = path ?? FileManager.default.homeDirectoryForCurrentUser.path
                let created = try await tmux.createSession(
                    baseName: baseName,
                    width: 200,
                    height: 50,
                    workingDirectory: workingDirectory,
                    reuseIfExists: ifMissing
                )
                return LocalRoomCreateOutcome(
                    sessionName: created.sessionName,
                    paneId: created.paneId,
                    serverID: created.serverID,
                    created: created.created
                )
            }
        }

        package static func executeRemoteCreateSession(
            command: CommandMessage,
            spec: CreateTmuxSession,
            gate: RoomCreationGate,
            tmuxService: TmuxService,
            core: (any PluginCore)?,
            defaultCommand: String?,
            modelShortcutDefaults: @MainActor () -> AgentModelShortcuts?,
            resolvedModelShortcutDefaults: (@MainActor (RoomLaunchPreparation) -> AgentModelShortcuts?)? = nil,
            modelPreferences: AgentModelPreferences?,
            hostID: UUID?
        ) async throws -> CommandResponseMessage {
            let canonicalName = TmuxService.sanitizedSessionBaseName(spec.sessionName)
            return try await gate.withLock(canonicalSessionName: canonicalName) {
                if spec.ifMissing == true, await tmuxService.sessionExists(named: canonicalName) {
                    let panes = await tmuxService.refreshPanes()
                    let existingPane = panes.first { $0.sessionName == canonicalName }
                    return CommandResponseMessage(
                        commandId: command.id,
                        success: true,
                        paneId: existingPane?.paneId,
                        sessionName: canonicalName,
                        sessionCreated: false
                    )
                }
                let requireLaunch = spec.requireAgentLaunch || spec.worktree != nil || (spec.providerID?.isEmpty == false)
                let effectivePath = spec.workingDirectory ?? (requireLaunch ? FileManager.default.homeDirectoryForCurrentUser.path : nil)
                let preparation = try await RoomLaunchPreparation.prepare(
                    path: effectivePath,
                    pluginID: spec.pluginID,
                    requireAgentLaunch: requireLaunch,
                    core: core,
                    worktree: spec.worktree,
                    providerID: spec.providerID,
                    overridingArguments: spec.extraArgs
                )
                let resolvedShortcuts: AgentModelShortcuts? = if preparation.launch == nil {
                    nil
                } else if let resolvedModelShortcutDefaults {
                    resolvedModelShortcutDefaults(preparation)
                } else {
                    modelShortcutDefaults()
                }
                return await Self.handleCreateSession(
                    command: command,
                    spec: spec,
                    preparation: preparation,
                    defaultCommand: defaultCommand,
                    modelShortcutDefaults: resolvedShortcuts,
                    modelPreferences: modelPreferences,
                    hostID: hostID,
                    tmuxService: tmuxService
                )
            }
        }

        package static func handleCreateSession(
            command: CommandMessage,
            spec: CreateTmuxSession,
            preparation: RoomLaunchPreparation,
            defaultCommand: String?,
            modelShortcutDefaults: AgentModelShortcuts?,
            modelPreferences: AgentModelPreferences?,
            hostID: UUID?,
            tmuxService: TmuxService
        ) async -> CommandResponseMessage {
            var preparedVaultLaunch: TmuxService.PreparedVaultLaunch?
            do {
                // The owning plugin core resolved `launch` (gated on its auto-run
                // setting); a nil launch means "open in a bare shell".
                let vaultLaunch = try await tmuxService.prepareVaultLaunch(preparation)
                preparedVaultLaunch = vaultLaunch
                let launch = vaultLaunch.preparation.launch
                let agentLaunch = vaultLaunch.agentLaunch

                let workingDirectory = preparation.workingDirectory
                    ?? FileManager.default.homeDirectoryForCurrentUser.path()

                // The config directory is not secret; launch environment values
                // take the stdin path below so they never enter tmux argv.
                var extraEnvironment: [String] = []
                if let configDir = spec.configDir {
                    extraEnvironment.append("CLAUDE_CONFIG_DIR=\(configDir)")
                }
                // A non-nil `spec.workingDirectory` means this was a
                // project or explicit directory request. Name the first window after the
                // launch command so the tab matches what's running; when
                // auto-run is off (`launch` is nil) fall back to the plugin's
                // CLI binary name ("claude") rather than the dashed plugin id.
                let initialTitle = AgentTabAutoTitle.resolvedInitialWindowTitle(
                    explicitName: spec.windowName,
                    worktreeName: spec.worktree?.name,
                    hasWorktree: spec.worktree != nil,
                    launch: spec.workingDirectory != nil ? launch : nil,
                    fallbackName: spec.workingDirectory != nil ? (defaultCommand ?? spec.pluginID) : "terminal 1"
                )
                let created: TmuxService.CreatedRoom
                let reusedExistingPaneWithoutLaunch: Bool
                if spec.ifMissing == true {
                    created = try await tmuxService.createSession(
                        baseName: spec.sessionName,
                        width: spec.width,
                        height: spec.height,
                        workingDirectory: workingDirectory,
                        runCommand: agentLaunch?.command,
                        extraEnvironment: extraEnvironment,
                        launchPayload: agentLaunch?.payload,
                        firstWindowName: initialTitle.name ?? "terminal 1",
                        firstWindowTitleOrigin: initialTitle.origin,
                        reuseIfExists: true,
                        promptLaunch: (agentLaunch != nil && launch != nil)
                            ? .init(pluginID: spec.pluginID, mode: .fresh, directory: workingDirectory)
                            : nil
                    )
                    reusedExistingPaneWithoutLaunch = !created.created
                } else if spec.reuseDirectorySession == true {
                    created = try await tmuxService.createOrReuseDirectoryPane(
                        workingDirectory: workingDirectory,
                        preferredBaseName: spec.sessionName,
                        width: spec.width,
                        height: spec.height,
                        runCommand: agentLaunch?.command,
                        extraEnvironment: extraEnvironment,
                        launchPayload: agentLaunch?.payload,
                        firstWindowName: initialTitle.name ?? "terminal 1",
                        firstWindowTitleOrigin: initialTitle.origin,
                        promptLaunch: (agentLaunch != nil && launch != nil)
                            ? .init(pluginID: spec.pluginID, mode: .fresh, directory: workingDirectory)
                            : nil
                    )
                    reusedExistingPaneWithoutLaunch = false
                } else {
                    created = try await tmuxService.createSession(
                        baseName: spec.sessionName,
                        width: spec.width,
                        height: spec.height,
                        workingDirectory: workingDirectory,
                        runCommand: agentLaunch?.command,
                        extraEnvironment: extraEnvironment,
                        launchPayload: agentLaunch?.payload,
                        firstWindowName: initialTitle.name ?? "terminal 1",
                        firstWindowTitleOrigin: initialTitle.origin,
                        reuseIfExists: false,
                        promptLaunch: (agentLaunch != nil && launch != nil)
                            ? .init(pluginID: spec.pluginID, mode: .fresh, directory: workingDirectory)
                            : nil
                    )
                    reusedExistingPaneWithoutLaunch = false
                }

                guard !reusedExistingPaneWithoutLaunch else {
                    vaultLaunch.cleanup()
                    if preparation.createdWorktreeDirectory != nil {
                        throw RoomReuseWorktreeConflictError(
                            sessionName: created.sessionName,
                            branchName: spec.worktree?.name
                        )
                    }
                    return CommandResponseMessage(
                        commandId: command.id,
                        success: true,
                        paneId: created.paneId,
                        sessionName: created.sessionName,
                        sessionCreated: false
                    )
                }

                try await vaultLaunch.awaitReady()

                try? await Task.sleep(for: .milliseconds(500))

                var initialization: AgentModelShortcutInitialization?
                if
                    let modelShortcutDefaults,
                    let captured = try? await tmuxService.captureWorkspacePane(target: created.paneId),
                    captured.identity.serverID == created.serverID {
                    initialization = .init(pane: captured.identity, defaults: modelShortcutDefaults)
                }
                if let initialization {
                    modelPreferences?.initialize(initialization, hostID: "local")
                }
                return CommandResponseMessage(
                    commandId: command.id,
                    success: true,
                    paneId: created.paneId,
                    sessionName: created.sessionName,
                    sessionCreated: created.created,
                    createdPaneScope: hostID.map { .init(hostID: $0, serverID: created.serverID) },
                    agentModelShortcuts: initialization
                )
            } catch {
                preparedVaultLaunch?.cleanup()
                return .failure(for: command.id, error: preparation.remoteFailureMessage(for: error))
            }
        }

        /// Executes `.selectTmuxSession` on the Host, verifying workspace identity,
        /// updating tmux & pane state, and driving the Host UI selection so cross-Room
        /// switches actually take effect (R03).
        package static func handleSelectSession(
            command: CommandMessage,
            spec: SelectTmuxSession,
            tmuxService: TmuxService,
            windowManager: MirrorWindowManager,
            onSelected: @MainActor (String, WorkspacePaneIdentity) -> Void
        ) async -> CommandResponseMessage {
            do {
                let target = try await tmuxService.captureWorkspacePane(target: TmuxService.sessionTarget(spec.sessionName))
                if let expected = command.expectedWorkspacePane, !expected.isSameSession(as: target.identity) {
                    return .failure(for: command.id, error: "The room changed. Refresh and try again.")
                }
                try await tmuxService.selectSession(spec.sessionName, expectedWorkspacePane: command.expectedWorkspacePane ?? target.identity)
                let allPanes = await tmuxService.refreshPanes()
                windowManager.updatePaneStates(from: allPanes)
                await onSelected(spec.sessionName, target.identity)
                return CommandResponseMessage(
                    commandId: command.id,
                    success: true,
                    paneId: target.info.paneId,
                    sessionName: spec.sessionName
                )
            } catch let error as VaultError {
                return .failure(for: command.id, error: "[\(error.errorCode)] \(error.localizedDescription)")
            } catch {
                return .failure(for: command.id, error: error.localizedDescription)
            }
        }

        package static func handleSharedTerminalLayout(
            command: CommandMessage,
            spec: SetSharedTerminalLayout,
            tmuxService: TmuxService,
            windowManager: MirrorWindowManager,
            connectionManager: ConnectedViewerManager?
        ) async -> CommandResponseMessage {
            if let identity = command.expectedWorkspacePane {
                do {
                    let target = TmuxService.sessionTarget(spec.sessionName)
                    _ = try await tmuxService.runWorkspaceCommand(
                        [["display-message", "-p", "-t", target, "#{session_id}"]],
                        target: target, identity: identity, scope: .session
                    )
                    if
                        let cached = tmuxService.panes.first(where: { $0.sessionName == spec.sessionName })?.workspaceIdentity,
                        !cached.isSameSession(as: identity) {
                        throw WorkspaceRecoveryError("The room changed while updating its layout. Try again.")
                    }
                } catch { return .failure(for: command.id, error: error.localizedDescription) }
            }
            let liveWindowIds = Set(tmuxService.layoutPanes.lazy
                .filter { $0.sessionName == spec.sessionName }
                .map(\.stableWindowId))
            guard liveWindowIds.contains(spec.leftWindowId) else {
                return .failure(for: command.id, error: "Left window no longer exists")
            }
            guard
                Set(spec.rightWindowIds).count == spec.rightWindowIds.count,
                spec.rightWindowIds.allSatisfy(liveWindowIds.contains),
                Set(spec.rightWindowIds).isDisjoint(with: spec.removedRightWindowIds ?? []),
                !spec.rightWindowIds.contains(spec.leftWindowId),
                spec.selectedRightWindowId.map(spec.rightWindowIds.contains) ?? spec.rightWindowIds.isEmpty
            else {
                return .failure(for: command.id, error: "Right-side windows are invalid")
            }

            let previous = windowManager.sharedTerminalLayoutForViewer(sessionName: spec.sessionName)
            let committed = await windowManager.setViewerTerminalLayout(spec)
            let broadcast = committed == nil ? nil : connectionManager?.enqueueSessionStateBroadcast()
            if spec.includeCommittedLayout == true {
                return CommandResponseMessage(commandId: command.id, success: true, sharedTerminalLayout: committed ?? previous)
            }
            // Older Viewers compare later edits with their last full snapshot.
            await broadcast?.value
            return .success(for: command.id)
        }

        private static func handleCreateWindow(
            command: CommandMessage,
            spec: CreateTmuxWindow,
            core: (any PluginCore)?,
            modelShortcutDefaults: (@MainActor (String?) -> AgentModelShortcuts?)?,
            modelPreferences: AgentModelPreferences?,
            hostID: UUID? = nil,
            tmuxService: TmuxService,
            windowManager: MirrorWindowManager,
            connectionManager: ConnectedViewerManager?
        ) async -> CommandResponseMessage {
            do {
                let created = try await TmuxWindowCreation.createWithResolvedProvider(
                    spec, core: core, tmux: tmuxService, expectedWorkspacePane: command.expectedWorkspacePane
                )
                let paneId = created.paneID
                let resolvedShortcuts = modelShortcutDefaults?(created.resolvedProviderID)

                // `refreshPanes()` early-returns the stale cached list when a
                // periodic refresh is already in flight, so the freshly-created
                // window can be missing on the first try (more likely on a slow
                // machine). If we push that stale state, the viewer's remote tab
                // bar never gains the new window. The pane definitely exists —
                // `new-window` just returned its id — so retry the refresh until
                // it shows up before pushing. Mirrors the split-window and
                // create-session paths.
                for attempt in 0..<PaneSurfaceRetry.attempts {
                    let allPanes = await tmuxService.refreshPanes()
                    windowManager.updatePaneStates(from: allPanes)
                    if allPanes.contains(where: { $0.paneId == paneId }) {
                        break
                    }
                    if attempt < PaneSurfaceRetry.attempts - 1 {
                        try? await Task.sleep(for: PaneSurfaceRetry.delay)
                    }
                }
                let capturedCreated = try? await tmuxService.captureWorkspacePane(
                    target: paneId,
                    expectedServerID: created.serverID
                )
                let validCaptured = capturedCreated.flatMap { captured in
                    (created.serverID == nil || captured.identity.serverID == created.serverID)
                        && (created.sessionName.isEmpty || captured.info.sessionName == created.sessionName)
                        ? captured
                        : nil
                }
                var initialization: AgentModelShortcutInitialization?
                if let resolvedShortcuts, let captured = validCaptured {
                    initialization = .init(pane: captured.identity, defaults: resolvedShortcuts)
                }
                if let initialization {
                    modelPreferences?.initialize(initialization, hostID: "local")
                }
                windowManager.recordUserInteraction(paneID: paneId)
                await connectionManager?.pushSessionStateToAll()
                let resolvedServerID = created.serverID ?? validCaptured?.identity.serverID
                let resolvedSessionName = created.sessionName.isEmpty
                    ? (validCaptured?.info.sessionName ?? spec.sessionName)
                    : created.sessionName
                return CommandResponseMessage(
                    commandId: command.id,
                    success: true,
                    paneId: paneId,
                    sessionName: resolvedSessionName,
                    windowId: validCaptured?.info.windowId,
                    tmuxWindowId: validCaptured?.info.tmuxWindowId,
                    windowName: validCaptured?.info.windowName,
                    windowIndex: validCaptured?.info.windowIndex,
                    createdPaneScope: hostID.flatMap { id in
                        resolvedServerID.map { .init(hostID: id, serverID: $0) }
                    },
                    agentModelShortcuts: initialization
                )
            } catch {
                return .failure(for: command.id, error: RoomLaunchPreparation.remoteFailureMessage(for: error))
            }
        }

        private static func handleCheckRunningProcesses(
            command: CommandMessage,
            spec: CheckRunningProcesses,
            tmuxService: TmuxService
        ) async -> CommandResponseMessage {
            do {
                let processes: [TmuxService.RunningProcess]
                let kind: WorkspaceRecoveryCloseRequest.Kind
                let target: String
                switch spec.target {
                case let .window(windowId):
                    processes = await tmuxService.runningProcesses(inWindow: windowId)
                    kind = .window
                    target = windowId
                case let .session(sessionName):
                    processes = await tmuxService.runningProcesses(inSession: sessionName)
                    kind = .session
                    target = TmuxService.sessionTarget(sessionName)
                }
                if let identity = command.expectedWorkspacePane {
                    _ = try await tmuxService.workspaceCloseRequest(kind, target: target, expected: identity)
                }
                let processInfos = processes.map {
                    RunningProcessInfo(paneIndex: $0.paneIndex, name: $0.name, isForeground: $0.isForeground)
                }
                return .success(for: command.id, runningProcesses: processInfos)
            } catch let error as VaultError {
                return .failure(for: command.id, error: "[\(error.errorCode)] \(error.localizedDescription)")
            } catch {
                return .failure(for: command.id, error: error.localizedDescription)
            }
        }

        package func handleKillWindow(
            command: CommandMessage,
            spec: KillTmuxWindow
        ) async -> CommandResponseMessage {
            let guards = makeCloseMembershipGuards(callerSourceKey: spec.workspaceSourceKey) { [weak self] authority, snapshot in
                try self?.verifyLocalWindowUnclaimedForClose(
                    windowID: command.expectedWorkspacePane?.windowID,
                    windowTarget: spec.windowId,
                    authority: authority,
                    snapshot: snapshot
                )
            }
            do {
                try await guards.refresh()
                try guards.check()
                // killWindow internally refreshes panes
                try await tmuxService.killWindow(
                    spec.windowId,
                    expectedWorkspacePane: command.expectedWorkspacePane,
                    skipArchive: spec.skipArchive == true,
                    archiveNote: spec.archiveNote,
                    expectedPaneCount: spec.expectedPaneCount,
                    expectedPaneIDs: spec.expectedPaneIDs,
                    refreshBeforePhysicalCloseCheck: guards.refresh,
                    beforePhysicalCloseCheck: guards.check
                )
                windowManager.updatePaneStates(from: tmuxService.panes)
                await connectedViewerManager?.pushSessionStateToAll()
                return .success(for: command.id)
            } catch let error as VaultError {
                return .failure(for: command.id, error: "[\(error.errorCode)] \(error.localizedDescription)")
            } catch {
                return .failure(for: command.id, error: error.localizedDescription)
            }
        }

        package func handleKillSession(
            command: CommandMessage,
            spec: KillTmuxSession
        ) async -> CommandResponseMessage {
            let guards = makeCloseMembershipGuards(callerSourceKey: spec.workspaceSourceKey) { [weak self] authority, snapshot in
                try self?.verifyLocalSessionUnclaimedForClose(
                    sessionID: command.expectedWorkspacePane?.sessionID,
                    sessionName: spec.sessionName,
                    authority: authority,
                    snapshot: snapshot
                )
            }
            do {
                _ = await tmuxService.refreshPanes()
                try await guards.refresh()
                try guards.check()
                // killSession internally refreshes panes
                try await tmuxService.killSession(
                    spec.sessionName,
                    expectedWorkspacePane: command.expectedWorkspacePane,
                    skipArchive: spec.skipArchive == true,
                    archiveNote: spec.archiveNote,
                    expectedPaneIDs: spec.expectedPaneIDs,
                    refreshBeforePhysicalCloseCheck: guards.refresh,
                    beforePhysicalCloseCheck: guards.check
                )
                windowManager.updatePaneStates(from: tmuxService.panes)
                await connectedViewerManager?.pushSessionStateToAll()
                return .success(for: command.id)
            } catch let error as VaultError {
                return .failure(for: command.id, error: "[\(error.errorCode)] \(error.localizedDescription)")
            } catch {
                return .failure(for: command.id, error: error.localizedDescription)
            }
        }

        package func handleCloseTerminalTab(command: CommandMessage, spec: CloseTerminalTab) async -> CommandResponseMessage {
            let guards = makeCloseMembershipGuards(callerSourceKey: spec.workspaceSourceKey) { [weak self] authority, snapshot in
                guard let self else { throw WorkspaceRecoveryError("Host is shutting down.") }
                switch spec.scope {
                case .pane:
                    let targetPaneID = spec.paneID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? command.paneId
                    try self.verifyLocalPaneMembershipForClose(
                        paneID: targetPaneID,
                        paneUUID: command.expectedWorkspacePane?.paneID,
                        expectedWorkspaceRoomID: spec.expectedWorkspaceRoomID,
                        requireUnclaimedMembership: spec.requireUnclaimedMembership == true,
                        authority: authority,
                        snapshot: snapshot
                    )
                case .window:
                    try self.verifyLocalWindowUnclaimedForClose(
                        windowID: command.expectedWorkspacePane?.windowID,
                        windowTarget: spec.windowID,
                        sessionName: spec.sessionName,
                        authority: authority,
                        snapshot: snapshot
                    )
                case .session:
                    try self.verifyLocalSessionUnclaimedForClose(
                        sessionID: command.expectedWorkspacePane?.sessionID,
                        sessionName: spec.sessionName,
                        authority: authority,
                        snapshot: snapshot
                    )
                }
            }
            let response: CommandResponseMessage
            do {
                try await guards.refresh()
                try guards.check()
                try await tmuxService.closeTerminalTab(
                    spec,
                    expectedWorkspacePane: command.expectedWorkspacePane,
                    hasIndependentResources: { sessionID in
                        let catalog = self.independentResourceCatalog
                        return catalog.files.contains { $0.resourceSessionID == sessionID }
                            || catalog.browsers.contains { $0.resourceSessionID == sessionID }
                            || catalog.simulators.contains { $0.resourceSessionID == sessionID }
                    },
                    refreshBeforePhysicalCloseCheck: guards.refresh,
                    beforePhysicalCloseCheck: guards.check
                )
                response = .success(for: command.id)
            } catch {
                await tmuxService.refreshPanes()
                response = .failure(for: command.id, error: error.localizedDescription)
            }
            let panes = tmuxService.panes
            updateResourceRooms(panes)
            windowManager.updatePaneStates(from: panes)
            await connectedViewerManager?.pushSessionStateToAll()
            return response
        }

        /// Removes any `$TMPDIR/ctrlx-drop-*` directories left over
        /// from a previous run. Called once at startup so the host doesn't
        /// accumulate per-drop landing directories indefinitely after
        /// crashes or unexpected shutdowns. Only matches our own
        /// `ctrlx-drop-` prefix so unrelated `$TMPDIR` content is left
        /// alone. Failures are silent — best-effort cleanup.
        private func sweepStaleDropDirectories() {
            let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            let fm = FileManager.default
            guard
                let entries = try? fm.contentsOfDirectory(
                    at: tmp,
                    includingPropertiesForKeys: nil
                )
            else { return }
            for entry in entries where entry.lastPathComponent.hasPrefix("ctrlx-drop-") {
                try? fm.removeItem(at: entry)
            }
        }

        /// Saves each file in `spec.files` to a unique subdirectory of
        /// `$TMPDIR`, builds the same shell-escaped path string the local
        /// drop path produces, then loads + pastes it into `command.paneId`
        /// via tmux's bracketed-paste buffer. The subdirectory is named
        /// `ctrlx-drop-<UUID>` so concurrent drops can't clobber each
        /// other; the original filename is preserved inside so
        /// downstream readers (Claude Code, vim, etc.) see a useful name.
        package func insertBrowserImage(_ image: ClipboardImage, target: AgentImageTarget) async throws {
            let spec = SendDroppedFiles(files: [.init(name: "browser-annotation.\(image.format.fileExtension)", data: image.data)], expectedAgent: target)
            let result = await Self.handleSendDroppedFiles(
                command: .init(paneId: target.paneID, command: spec.commandType), spec: spec,
                tmuxService: tmuxService, currentPane: { [windowManager] in windowManager.paneStates[$0] }
            )
            guard result.success else { throw AgentImageError.message(result.error ?? "Could not add the screenshot.") }
        }

        package static func handleSendDroppedFiles(
            command: CommandMessage,
            spec: SendDroppedFiles,
            tmuxService: TmuxService,
            currentPane: @MainActor (String) -> PaneState?
        ) async -> CommandResponseMessage {
            let receivedAt = AgentWorkflowInputGate.receivedAt ?? .now
            func validateRecipient() throws {
                if let target = spec.expectedAgent {
                    guard target.paneID == command.paneId else { throw AgentImageError.message("Image recipient does not match the target pane.") }
                    try target.validate(currentPane(command.paneId))
                }
            }
            do { try validateRecipient() }
            catch { return .failure(for: command.id, error: error.localizedDescription) }
            guard !spec.files.isEmpty else {
                return .failure(for: command.id, error: "No files in drop payload")
            }
            // Local uploads and legacy Viewers also enter here without the socket executor.
            if tmuxService.workflowInputGate?.admitEdit(paneID: command.paneId, receivedAt: receivedAt) == false {
                return .failure(for: command.id, error: AgentWorkflowInputGate.rejectedInput.localizedDescription)
            }

            // Decode each file's bytes once into a local array. `DroppedFile.data`
            // base64-decodes on every access, so reading it for both the size
            // check and the write below would do the work twice per file.
            var decoded: [(name: String, data: Data)] = []
            decoded.reserveCapacity(spec.files.count)
            var totalBytes = 0
            for file in spec.files {
                guard let data = file.data else {
                    return .failure(for: command.id, error: "File '\(file.name)' had no data")
                }
                totalBytes += data.count
                decoded.append((file.name, data))
            }

            // Defence-in-depth size cap. The viewer enforces the same limit
            // before the upload starts; this catches a structurally-valid
            // payload that bypasses the viewer check.
            guard totalBytes <= SendDroppedFiles.maxRawBytes else {
                return .failure(for: command.id, error: "Dropped files exceed maximum size")
            }

            // Verify the target pane still exists before writing files to
            // disk. If the pane was killed between the user's drop and this
            // handler we'd otherwise leave orphan files in $TMPDIR.
            let panes = await tmuxService.refreshPanes()
            guard panes.contains(where: { $0.paneId == command.paneId }) else {
                return .failure(for: command.id, error: "Pane \(command.paneId) not found")
            }
            if
                let expected = command.expectedWorkspacePane,
                !expected.isSamePane(as: panes.first(where: { $0.paneId == command.paneId })?.workspaceIdentity) {
                return .failure(for: command.id, error: "The terminal changed before the files arrived. Select the restored terminal and try again.")
            }

            if
                let target = spec.expectedAgent,
                !panes.contains(where: { $0.paneId == target.paneID && $0.sessionName == target.sessionName
                        && ($0.tmuxWindowId ?? "\($0.sessionName):\($0.windowIndex)") == target.windowID
                }) {
                return .failure(for: command.id, error: "The Agent pane moved. Choose the recipient again.")
            }

            // Save each file under a dedicated subdirectory so duplicate
            // names across drops can't collide.
            let dropDir = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("ctrlx-drop-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(
                    at: dropDir,
                    withIntermediateDirectories: true
                )
            } catch {
                return .failure(
                    for: command.id,
                    error: "Failed to create drop folder: \(error.localizedDescription)"
                )
            }

            // Within a single drop two files can share `lastPathComponent` (e.g.
            // two `README.md` from different folders). Track names already used
            // in this drop and append a counter suffix on collision so the
            // second `.atomic` write doesn't silently clobber the first.
            var usedNames: Set<String> = []
            var savedURLs: [URL] = []
            for entry in decoded {
                // Sanitize the filename — `lastPathComponent` returns `..`,
                // `.`, `/`, and NUL-bearing names verbatim, so an explicit
                // reject list is needed to keep writes confined to
                // `dropDir`. Anything that fails the check gets replaced
                // with a UUID so the drop still completes (and we don't
                // leak the invalid name through an error message).
                let baseName = (entry.name as NSString).lastPathComponent
                let isInvalid = baseName.isEmpty
                    || baseName == "."
                    || baseName == ".."
                    || baseName.contains("/")
                    || baseName.contains("\0")
                let candidate = isInvalid ? UUID().uuidString : baseName
                let safeName = Self.uniqueDropName(candidate, in: &usedNames)
                let target = dropDir.appendingPathComponent(safeName)
                do {
                    try entry.data.write(to: target, options: .atomic)
                } catch {
                    return .failure(
                        for: command.id,
                        error: "Failed to write \(safeName): \(error.localizedDescription)"
                    )
                }
                savedURLs.append(target)
            }

            guard let content = DroppedPathFormatter.format(urls: savedURLs) else {
                return .failure(for: command.id, error: "No valid paths after saving files")
            }

            do {
                // Per-drop buffer name — see TerminalContainerView for why
                // a stable name can lose drops under rapid double-drop.
                try Task.checkCancellation()
                try validateRecipient()
                try await AgentWorkflowInputGate.$receivedAt.withValue(receivedAt) {
                    try await tmuxService.loadAndPasteBuffer(
                        target: command.paneId,
                        content: spec.expectedAgent == nil ? content : " \(content) ",
                        bufferName: "ctrlx-drop-\(UUID().uuidString.prefix(8))",
                        expectedWorkspacePane: command.expectedWorkspacePane
                    )
                }
                return .success(for: command.id)
            } catch let error as VaultError {
                return .failure(for: command.id, error: "[\(error.errorCode)] \(error.localizedDescription)")
            } catch {
                return .failure(for: command.id, error: error.localizedDescription)
            }
        }

        /// Returns `name` unchanged on first use, otherwise inserts a `-N`
        /// counter before the extension until a free slot is found. Mutates
        /// `usedNames` so the caller can reuse it across the iteration.
        private static func uniqueDropName(
            _ name: String,
            in usedNames: inout Set<String>
        ) -> String {
            if usedNames.insert(name).inserted {
                return name
            }
            let ns = name as NSString
            let stem = ns.deletingPathExtension
            let ext = ns.pathExtension
            var index = 1
            while true {
                let candidate = ext.isEmpty
                    ? "\(stem)-\(index)"
                    : "\(stem)-\(index).\(ext)"
                if usedNames.insert(candidate).inserted {
                    return candidate
                }
                index += 1
            }
        }

        /// Sets up the viewer connection manager for connecting to remote Mac hosts.
        private func setupViewerConnectionManager() async {
            guard keyPair != nil else {
                logger.error("Cannot set up ViewerConnectionManager: no key pair")
                return
            }

            do {
                let manager = try await ViewerConnectionManager()
                manager.configureQuickPhraseSync(store: settings.quickPhrases)
                viewerConnectionManager = manager

                // Create session store for remote sessions
                let store = RoomStore()
                remoteRoomStore = store

                // Wire per-session status updates from remote hosts (the plugin
                // status path replaces the old hook-event forwarding).
                manager.onAgentSessionStatus = { [weak store] status in
                    store?.handleAgentStatus(status)
                }

                // Wire the host's plugin presentation set into the store so
                // project-row agent badges resolve the plugin's `short_name`
                // (e.g. "claude") instead of falling back to the plugin id
                // (e.g. "claude-code"). Same source iOS uses for remote
                // projects (issue #705); without this the Mac viewer never
                // stored presentations and every badge showed the raw id.
                Self.wirePresentationSink(on: manager, into: store)

                // Wire session state updates from remote hosts.
                // After applying the update, prune any remote-editor edits whose
                // sessions the host has ended — otherwise those entries leak until quit.
                manager.onSessionState = { [weak self, weak store, weak remoteEditorContentStore] state in
                    if let self {
                        self.recoveredWorkspaceDrafts.updateRemote(state, editors: self.remoteEditorContentStore)
                        self.workbenchHooks.updateViewerRecovery(state)
                    }
                    store?.handleStateUpdate(state)
                    if let self {
                        let hostName = self.settings.getHostPairing(id: state.pairId)?.displayName ?? state.pairId
                        self.workspaceRoomStore.handleRemoteHostSessionState(
                            pairID: state.pairId,
                            hostID: state.workspaceIdentity?.hostID,
                            hostName: hostName,
                            supportsWorkspaceRooms: state.supportsWorkspaceRooms == true,
                            revision: state.workspaceRoomsRevision
                        )
                        if state.supportsWorkspaceRooms == true, !self.workspaceRoomStore.pendingRemoteNoteUnpins(forPairID: state.pairId).isEmpty {
                            Task { [weak self] in
                                await self?.drainPendingRemoteNoteUnpins(forPairID: state.pairId)
                            }
                        }
                        let needsScopeProbe = self.workspaceRoomStore.needsRemoteScopeProbe(pairID: state.pairId)
                        if
                            needsScopeProbe
                            || !self.workspaceRoomStore.isAuthoritativeOnline
                            || (self.settings.primaryRoomHostPairID == state.pairId && self.workspaceRoomStore.source != .primaryRemoteHost(pairID: state.pairId, hostID: state.workspaceIdentity?.hostID ?? UUID(), hostName: hostName)) {
                            Task { [weak self] in
                                await self?.refreshWorkspaceRoomSource()
                            }
                        }
                    }
                    guard let remoteEditorContentStore else { return }
                    let activeIds = Set(state.paneStates.values.compactMap { pane in
                        pane.editorSession.map { RemoteEditorContentStore.Key(hostID: state.pairId, sessionID: $0.sessionId) }
                    })
                    remoteEditorContentStore.retainOnly(activeSessionIds: activeIds, hostID: state.pairId)
                }
                Self.wireAgentNotes(on: manager, into: agentNotes)

                // Materialize pre-baked notifications pushed by remote hosts over
                // the live socket as local desktop notifications — the same alerts
                // a paired iOS device shows. This lets a connected Mac viewer learn
                // about remote agent activity (needs-permission, done, questions…)
                // without watching the viewer window. `pairId` is the host's key, so
                // tapping the banner reveals the originating remote session.
                manager.onAgentNotification = { [weak self, weak store] notification in
                    guard let self else { return }
                    let paneState = notification.sessionId.flatMap {
                        store?.paneStates[PaneKey(pairId: notification.pairId, paneId: $0)]
                    }
                    let presentation = AgentNotificationPresentation(
                        title: notification.title,
                        subtitle: notification.subtitle,
                        body: notification.body,
                        paneState: paneState,
                        agentID: notification.agentID,
                        eventType: notification.eventType,
                        orbiter: notification.orbiter,
                        workflow: notification.workflow,
                        schedule: notification.schedule,
                        stableEventID: notification.stableEventID
                    )
                    self.terminalNotificationService.showNotification(
                        notification.sessionId ?? "system",
                        presentation,
                        notification.pairId
                    )
                }

                // Wire partner key received to persist in settings
                manager.onPartnerKeyReceived = { [weak self] hostId, publicKey, publicKeyId in
                    guard let self else { return }
                    guard let host = settings.getHostPairing(id: hostId) else { return }
                    let updatedHost = PairedHost(
                        id: host.id,
                        hostName: host.hostName,
                        username: host.username,
                        partnerPublicKey: publicKey,
                        partnerPublicKeyId: publicKeyId,
                        pairedAt: host.pairedAt,
                        customName: host.customName
                    )
                    settings.updateHostPairing(updatedHost)
                }

                // Clear sessions when a remote host disconnects
                manager.onHostDisconnected = { [weak self, weak store] hostId in
                    if let self {
                        self.workbenchHooks.suspendViewerRecovery(hostId)
                        self.recoveredWorkspaceDrafts.suspendRemote(hostId, editors: self.remoteEditorContentStore)
                        self.workspaceRoomStore.handleRemoteHostDisconnected(pairID: hostId)
                    }
                    store?.clearRooms(for: hostId)
                }

                // A viewer-side transport interruption has the same UI effect
                // on macOS, but remains a distinct lifecycle signal so iOS can
                // keep a finite Agent monitor alive while it reconnects.
                manager.onTransportInterrupted = { [weak self, weak store] hostId in
                    if let self {
                        self.workbenchHooks.suspendViewerRecovery(hostId)
                        self.recoveredWorkspaceDrafts.suspendRemote(hostId, editors: self.remoteEditorContentStore)
                        self.workspaceRoomStore.handleRemoteHostDisconnected(pairID: hostId)
                    }
                    store?.clearRooms(for: hostId)
                }

                // Handle unpair notifications from remote hosts
                manager.onUnpaired = { [weak self, weak store] hostId in
                    if let self {
                        self.handleRemoteHostUnpaired(hostId)
                    } else {
                        store?.clearRooms(for: hostId)
                    }
                }

                localEgressProxyManager.configure(
                    settings: settings,
                    viewerConnectionManager: manager
                ) { [weak self] activePorts in
                    guard let self else { return }
                    let relayHosts = EgressDomainValidator.hostFromURLString(self.settings.externalServerURL).map { Set([$0]) } ?? []
                    Task {
                        await self.hostEgressGateway.updateRuntimeContext(
                            selfRelayHosts: relayHosts,
                            localEgressPorts: activePorts
                        )
                    }
                }
                manager.onEgressTunnelMessage = { [weak self] hostId, message, epoch in
                    self?.localEgressProxyManager.handleInboundTunnelMessage(hostID: hostId, message: message, epoch: epoch)
                }
                manager.onEgressSessionReset = { [weak self] hostId, newEpoch in
                    self?.localEgressProxyManager.handleRemoteSessionReset(hostID: hostId, newEpoch: newEpoch)
                }
                manager.onEgressAuthorizationChanged = { [weak self] hostId, authorized in
                    self?.localEgressProxyManager.handleAuthorizationChanged(hostID: hostId, authorized: authorized)
                }
                manager.onRoomsChanged = { [weak self] pairID, revision in
                    self?.workspaceRoomStore.handleRevisionHint(revision, fromPairID: pairID)
                }
                await localEgressProxyManager.reconcileAll()

                logger.info("ViewerConnectionManager set up successfully")
            } catch {
                logger.error("Failed to set up ViewerConnectionManager: \(error)")
            }
        }

        package func handleRemoteHostUnpaired(_ hostId: String) {
            logger.info("Host unpaired remotely", metadata: ["hostId": "\(hostId)"])
            let remainingRoutes = Set(["local"] + settings.pairedHosts.map(\.id).filter { $0 != hostId })
            reconcileRemovedWorkflowHosts(availableRoutes: remainingRoutes, fallbackRoute: "local")
            workbenchHooks.suspendViewerRecovery(hostId)
            recoveredWorkspaceDrafts.suspendRemote(hostId, editors: remoteEditorContentStore)
            workspaceRoomStore.handleRemoteHostDisconnected(pairID: hostId)
            workspaceRoomStore.clearPendingRemoteNoteUnpins(forPairID: hostId)
            workspaceRoomStore.clearProbedRemotePairID(hostId)
            let clearedPrimary = settings.primaryRoomHostPairID == hostId
            if clearedPrimary {
                settings.primaryRoomHostPairID = nil
            }
            remoteRoomStore?.clearRooms(for: hostId)
            settings.removeHostPairing(id: hostId)
            if workspaceRoomStore.source != .unconfigured || clearedPrimary {
                Task { [weak self] in
                    await self?.refreshWorkspaceRoomSource()
                }
            }
            Task { await self.localEgressProxyManager.handleHostUnpaired(hostId) }
        }

        /// Syncs persisted Host A egress policy, Relay anti-loop host, and active local proxy ports.
        public func syncHostEgressGatewayPolicy() async {
            let relayHosts = EgressDomainValidator.hostFromURLString(settings.externalServerURL).map { Set([$0]) } ?? []
            await hostEgressGateway.updatePolicy(
                settings.egressGatewayPolicy,
                selfRelayHosts: relayHosts,
                localEgressPorts: localEgressProxyManager.activeLocalPorts
            )
        }

        /// Updates public-key-bound egress authorization for a paired viewer and pushes live policy state.
        @discardableResult
        public func setViewerEgressAuthorized(_ authorized: Bool, for viewerID: String) async -> Bool {
            let updated = settings.setViewerEgressAuthorized(authorized, for: viewerID)
            guard updated else { return false }
            await connectedViewerManager?.refreshEgressAuthorization(for: viewerID)
            return true
        }

        /// Confirms a legacy pairing against an immutable dialog snapshot and the verified live
        /// authenticated Mac handshake epoch, then atomically enables egress and pushes live policy state.
        @discardableResult
        public func confirmLegacyViewerEgressAuthorization(
            _ request: LegacyPairingConfirmationRequest
        ) async -> LegacyEgressUpgradeResult {
            let liveState = await connectedViewerManager?.verifiedLiveEgressClientState(for: request.viewerID) ?? .disconnected
            let result = settings.confirmLegacyPairingAndAuthorizeEgress(request, liveState: liveState)
            guard result == .authorized else { return result }
            await connectedViewerManager?.refreshEgressAuthorization(for: request.viewerID)
            return .authorized
        }

        /// Propagates updated Relay server hostname into both Host A and Host B anti-loop guards.
        public func syncRelayServerURLForEgress() async {
            await localEgressProxyManager.updateRelayServerURL(settings.externalServerURL)
            await syncHostEgressGatewayPolicy()
        }

        public func makeAuxiliaryWorkflowNavigation() -> AgentWorkflowNavigation {
            let nav = AgentWorkflowNavigation(unconfirmedStartStore: unconfirmedWorkflowStartStore)
            nav.isRouteAvailable = { [weak self] route in
                guard let self else { return false }
                return route == "local" || self.settings.pairedHosts.contains { $0.id == route }
            }
            registerAuxiliaryWorkflowNavigation(nav)
            return nav
        }

        public func registerAuxiliaryWorkflowNavigation(_ navigation: AgentWorkflowNavigation) {
            auxiliaryWorkflowNavigations = auxiliaryWorkflowNavigations.filter { $0.value.value != nil }
            auxiliaryWorkflowNavigations[ObjectIdentifier(navigation)] = WeakAuxiliaryWorkflowNavigation(navigation)
        }

        public func unregisterAuxiliaryWorkflowNavigation(_ navigation: AgentWorkflowNavigation) {
            auxiliaryWorkflowNavigations.removeValue(forKey: ObjectIdentifier(navigation))
        }

        /// Reconciles removed remote Hosts across `workflowNavigation` and any live
        /// auxiliary popover navigations (`MacAgentWorkflowsButton`). Blocking drafts from
        /// auxiliary popovers whose Host disappeared are handed off to `workflowNavigation`
        /// so the floating preservation panel keeps them accessible for copy/discard even
        /// after the toolbar button unmounts.
        public func reconcileRemovedWorkflowHosts(availableRoutes: Set<String>, fallbackRoute: String?) {
            auxiliaryWorkflowNavigations = auxiliaryWorkflowNavigations.filter { $0.value.value != nil }
            var handedOff: [AgentWorkflowNavigation.ActiveSheetStartDraft] = []
            for box in auxiliaryWorkflowNavigations.values {
                guard let aux = box.value else { continue }
                handedOff.append(contentsOf: aux.extractRemovedHostDrafts(availableRoutes: availableRoutes))
            }
            workflowNavigation.reconcileRemovedHosts(availableRoutes: availableRoutes, fallbackRoute: fallbackRoute)
            if !handedOff.isEmpty {
                workflowNavigation.adoptPreservedRemovedHostDrafts(handedOff, availableRoutes: availableRoutes)
            }
        }

        package static func wireAgentNotes(on manager: ViewerConnectionManager, into notes: AgentNotesStore) {
            let receive = manager.onSessionState
            manager.onSessionState = { [weak notes] state in
                notes?.reconcile(state)
                receive?(state)
            }
        }

        /// Routes a host's pushed plugin presentation set into the viewer's
        /// `RoomStore`, keeping the (non-persisted) presentation cache the
        /// remote UI reads from in sync with the host's enabled plugins.
        ///
        /// Extracted from `setupViewerConnectionManager` so the sink can be
        /// unit-tested: issue #705 was a *missing* sink — the Mac viewer never
        /// stored presentations, so `RoomStore.presentation(forPluginID:)`
        /// always returned nil and every remote project-row badge fell back to
        /// the raw plugin id ("claude-code") instead of the plugin's
        /// `short_name` ("claude"). iOS wires the identical sink in
        /// `ContentView.setupConnectionManagerHandlers`.
        package static func wirePresentationSink(
            on manager: ViewerConnectionManager,
            into store: RoomStore
        ) {
            manager.onPluginPresentations = { [weak store] presentations in
                store?.handlePluginPresentations(presentations)
            }
        }

        /// Connect to a newly paired host after the pairing code flow.
        public func connectToNewlyPairedHost(_ host: PairedHost) async {
            guard let manager = viewerConnectionManager else {
                logger.warning("Cannot connect to new host: viewer connection manager not initialized")
                return
            }

            guard let serverURL = URL(string: settings.externalServerURL) else {
                logger.error("Invalid server URL for host connection")
                return
            }

            logger.info("Connecting to newly paired host: \(host.displayName)")
            await manager.connect(
                to: host,
                serverURL: serverURL,
                deviceId: settings.deviceId,
                deviceName: deviceNameClient.current()
            )
            // #12: Recompute the active Relay account Host scope immediately when a new Host is paired.
            await refreshWorkspaceRoomSource()
        }

        private func autoConnectIfConfigured() async {
            // Auto-connect to all paired viewers if configured (host mode)
            if
                settings.autoConnectToServer,
                settings.isPaired,
                let connectionManager = connectedViewerManager {
                await connectionManager.connectAll()
            }

            // Auto-connect to all paired hosts if configured (viewer mode)
            if
                settings.autoConnectToServer,
                settings.hasRemoteHosts,
                let manager = viewerConnectionManager,
                let serverURL = URL(string: settings.externalServerURL) {
                await manager.connectAll(
                    pairedHosts: settings.pairedHosts,
                    serverURL: serverURL,
                    deviceId: settings.deviceId,
                    deviceName: deviceNameClient.current()
                )
            }
        }

        /// Connect to a newly paired viewer
        private func connectToNewlyPairedViewer(_ viewer: PairedViewer) async {
            // A viewer just paired → the relay started this host's trial. Refresh
            // so the toolbar trial badge appears now rather than at the next poll.
            // Kept above the guard below so it fires even in the (unusual) case
            // where the connection manager isn't initialized yet.
            await licenseManager.refreshStatus()

            guard let connectionManager = connectedViewerManager else {
                logger.warning("Cannot connect to new viewer: connection manager not initialized")
                return
            }

            logger.info("Connecting to newly paired viewer: \(viewer.displayName)")
            await connectionManager.connect(to: viewer)
        }

        /// Applies an `OSC 9;4` progress update from `PaneStreamManager`.
        /// Stores the value on `MirrorWindowManager.paneStates` so the host
        /// sidebar and viewers (iOS, Mac-as-viewer) read from one source of
        /// truth. The host UI updates synchronously through the assignment.
        /// Pushing to viewers is coalesced with a 150ms trailing throttle so a
        /// determinate stream stepping 0 → 100% in 1% increments collapses
        /// into a single relay send instead of 100 — value-equality alone
        /// only drops repeats, not actual change rate.
        private func applyProgressUpdate(paneId: String, state: TerminalProgressState) {
            let changed = windowManager.setPaneProgress(state, for: paneId)
            guard changed, let connectionManager = connectedViewerManager else { return }
            pendingProgressPush?.cancel()
            pendingProgressPush = Task {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                await connectionManager.pushSessionStateToAll()
            }
        }
    }
#endif

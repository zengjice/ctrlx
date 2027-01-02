import AppKit
import CtrlxBrowserBridge
import CtrlxNetworking
import CtrlxSimulatorProtocol
import Dependencies
import Foundation
import Logging
import Observation

/// Legacy display route. New human pages are Host-local and require a source pane.
package struct ManualBrowserTarget: Equatable, Sendable {
    package let hostID: String?
    package let sessionName: String

    package init(hostID: String? = nil, sessionName: String) {
        self.hostID = hostID
        self.sessionName = sessionName
    }

    package init?(route: [String: String]) {
        guard route["manual"] == "true", let session = route["session"], !session.isEmpty else { return nil }
        self.init(hostID: route["host"], sessionName: session)
    }

    package func route(workspaceID: UUID) -> [String: String] {
        var route = ["workspace": workspaceID.uuidString, "manual": "true", "session": sessionName]
        route["host"] = hostID
        return route
    }
}

package enum AgentBrowserSettingsSection: String, Sendable {
    case general
    case passwords
}

/// One Chromium runtime per CtrlX process. Page state outlives SwiftUI tab
/// representations; authority (agent run) is distinct from UI routing (pane).
@MainActor
final public class AgentBrowserService: NSObject, @preconcurrency CXBrowserHostDelegate {
    public static func prepareApplication() {
        _ = CXBrowserPrepareApplication()
        CXBrowserSetDiagnosticsDelegate(AppKitDiagnostics.shared)
    }

    package var runtime: (any CXBrowserRuntime)?
    package var extensionStore: BrowserExtensionStore?
    package var extensionOperationInProgress = false
    package var extensionControl: BrowserExtensionControl?
    package var extensionCleanupTask: Task<Void, Never>?
    private var workspaces: [UUID: AgentBrowserWorkspace] = [:]
    package private(set) var tabs: [String: AgentBrowserTabState] = [:]
    package lazy var bookmarks = BrowserBookmarkStore()
    @Dependency(BrowserDownloadsLocation.self) private var downloadsLocation
    package lazy var downloadStore = HostBrowserDownloadStore(directory: downloadsLocation.directory())
    package var resolveResourceRoom: ((UUID) throws -> ResourceRoom)?
    private let parkingID = UUID()
    private lazy var parkingWindow: NSWindow = {
        _ = NSApplication.shared
        let window = AgentBrowserParkingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_000, height: 700),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isExcludedFromWindowsMenu = true
        return window
    }()

    package var onTabsChanged: (() -> Void)?
    package var agentIDForPane: (String) -> AgentID? = { _ in nil }
    package var imageTargetForPane: (String) -> AgentImageTarget? = { _ in nil }
    package var resolveSourcePane: (@MainActor (String, String) async throws -> PaneInfo)?
    package var resolveResourceIdentity: (@MainActor (SimulatorOwner) async -> AgentResourceIdentity?)?
    private var detachingTabs: Set<String> = []
    private var publishTask: Task<Void, Never>?
    private var routePanes: [PaneInfo] = []

    package func publishBrowserTabs() {
        guard publishTask == nil else { return }
        publishTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            self?.publishTask = nil
            self?.onTabsChanged?()
        }
    }

    package var remoteControls: [UUID: BrowserControlLease] = [:]
    package var browserAudioStreams: [UUID: BrowserAudioStream] = [:]
    package var browserAudioRevisions: [UUID: UInt64] = [:]
    package var sendBrowserAudio: (@MainActor (String, RemoteBrowserAudio) async -> Void)?
    package var remoteCaptures: Set<UUID> = []
    package var controlExpiryTask: Task<Void, Never>?
    // Stable display-route identity survives session renames and is not an
    // agent credential. Native popup callbacks inherit it from the parent.
    private var manualRoutes: [String: (workspaceID: UUID, target: ManualBrowserTarget)] = [:]
    private var resolvePane: (@MainActor (Int32) async throws -> PaneInfo)?
    private let startRuntime: @MainActor (AgentBrowserService) throws -> any CXBrowserRuntime
    private var startupError: (any Error)?
    private var closing = false
    @Dependency(ExternalApplicationClient.self) private var externalApplication
    private let logger = Logger(label: "com.ctrlx.agent-browser")

    public override init() {
        self.startRuntime = Self.createAndStartRuntime
        super.init()
    }

    /// Tests inject the native boundary without starting Chromium or touching a profile.
    package init(runtime: any CXBrowserRuntime, extensionStore: BrowserExtensionStore? = nil) {
        self.runtime = runtime
        self.extensionStore = extensionStore
        self.startRuntime = Self.createAndStartRuntime
        super.init()
    }

    package init(startRuntime: @escaping @MainActor (AgentBrowserService) throws -> any CXBrowserRuntime) {
        self.startRuntime = startRuntime
        super.init()
    }

    package func configure(resolvePane: @escaping @MainActor (Int32) async throws -> PaneInfo) {
        guard !closing else { return }
        self.resolvePane = resolvePane
    }

    package static func stateDirectory(arguments: [String] = CommandLine.arguments) throws -> URL {
        if arguments.contains("--e2e-browser-mock-keychain"), !arguments.contains("--e2e-test") {
            throw ManualBrowserError.creation("Mock keychain requires an isolated E2E host.")
        }
        if arguments.contains("--e2e-test") {
            guard
                let index = arguments.firstIndex(of: "--ctrlx-state-root"),
                index + 1 < arguments.count else { throw ManualBrowserError.unavailable }
            return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
                .appendingPathComponent("agent-browser", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ctrlx/agent-browser", isDirectory: true)
    }

    private static func createAndStartRuntime(_ service: AgentBrowserService) throws -> any CXBrowserRuntime {
        guard let runtime = CXBrowserCreateRuntime() else {
            throw ManualBrowserError.creation(CXBrowserLoadError() ?? "The bundled Chromium runtime is unavailable.")
        }
        let fm = FileManager.default
        let state = try stateDirectory()
        let profile: URL
        if CommandLine.arguments.contains("--e2e-test") {
            let name = CommandLine.arguments.contains("--e2e-browser-mock-keychain")
                ? "browser-mock-profile" : "browser-profile"
            profile = state.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
        } else {
            let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            profile = support.appendingPathComponent("CtrlX/AgentBrowser", isDirectory: true)
        }
        for directory in [profile, state] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // CEF canonicalizes the root itself. Resolve /var ↔ /private/var for
        // both paths or Chromium silently disables persistent cookies.
        try runtime.start(
            with: service,
            profile: profile.resolvingSymlinksInPath().path,
            state: state.resolvingSymlinksInPath().path
        )
        service.extensionStore = BrowserExtensionStore(profile: profile)
        return runtime
    }

    package func prepareForAgentRequests(state: String) async throws {
        let expected = try Self.stateDirectory().resolvingSymlinksInPath()
        guard URL(fileURLWithPath: state).resolvingSymlinksInPath().path == expected.path else {
            throw ManualBrowserError.creation("Browser state belongs to a different CtrlX host. No browser was started.")
        }
        try await ensureStarted()
    }

    package func ensureStarted() async throws {
        try Task.checkCancellation()
        guard !closing else { throw ManualBrowserError.unavailable }
        if let startupError {
            throw startupError
        }
        if runtime == nil {
            guard resolvePane != nil else { throw ManualBrowserError.unavailable }
            do {
                runtime = try startRuntime(self)
            } catch {
                startupError = error
                logger.error("Agent Browser startup failed: \(error.localizedDescription)")
                throw error
            }
        }
        guard
            let runtime, runtime.responds(to: #selector(CXBrowserRuntime.isReady)),
            runtime.responds(to: #selector(CXBrowserRuntime.startupError)) else {
            throw ManualBrowserError.unavailable
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !runtime.isReady() {
            guard !closing else { throw ManualBrowserError.unavailable }
            if let message = runtime.startupError() {
                let error = ManualBrowserError.creation(message)
                startupError = error
                logger.error("Agent Browser startup failed: \(message)")
                throw error
            }
            guard ContinuousClock.now < deadline else {
                throw ManualBrowserError.creation("Chromium startup timed out. No page action was sent.")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
        guard !closing else { throw ManualBrowserError.unavailable }
    }

    package func register(_ workspace: AgentBrowserWorkspace) {
        workspaces[workspace.id] = workspace
        reconcileWorkspaces()
        for tab in tabs.values where workspaces[tab.workspaceID] == nil && workspace.acceptsSession(tab.sessionName) {
            guard !routePanes.contains(where: { $0.paneId == tab.paneID }) else { continue }
            tab.workspaceID = workspace.id
            workspace.onCreate(tab, tab.parentID)
            workspace.onChange(tab)
        }
    }

    /// Display ownership follows the source pane, independently of native page lifetime.
    private func reconcileWorkspaces() {
        for tab in tabs.values where tab.manualTarget?.hostID == nil {
            if tab.resourceSessionID != nil {
                let workspace = workspaces.values.first { $0.acceptsTab?(tab) == true }
                    ?? workspaces.values.first { $0.acceptsTab == nil && $0.acceptsSession(tab.sessionName) }
                movePresentation(tab, to: workspace)
                continue
            }
            guard let pane = sourcePane(for: tab, in: routePanes) else { continue }
            movePresentation(tab, to: displayWorkspace(for: tab, pane: pane))
        }
    }

    private func sourcePane(for tab: AgentBrowserTabState, in panes: [PaneInfo]) -> PaneInfo? {
        if let source = tab.sourceAgentID {
            return source.resolve(in: panes, identity: { pane in
                pane.workspaceIdentity.map { .init(hostID: source.hostID, paneID: $0.paneID) }
            }).value
        }
        let matches = panes.filter { $0.paneId == tab.paneID }
        return matches.count == 1 ? matches.first : nil
    }

    private func displayWorkspace(for tab: AgentBrowserTabState, pane: PaneInfo) -> AgentBrowserWorkspace? {
        workspaces.values.first { $0.acceptsTab?(tab) == true }
            ?? workspaces.values.first { $0.acceptsTab == nil && $0.acceptsPane(pane) }
            ?? workspaces.values.first { $0.acceptsTab == nil && $0.acceptsSession(pane.sessionName) }
    }

    private func movePresentation(_ tab: AgentBrowserTabState, to workspace: AgentBrowserWorkspace?) {
        let id = workspace?.id ?? parkingID
        guard tab.workspaceID != id else { return }
        detachingTabs.insert(tab.identifier)
        workspaces[tab.workspaceID]?.onDetach(tab)
        detachingTabs.remove(tab.identifier)
        tab.workspaceID = id
        if let routeID = tab.manualRouteID, let route = manualRoutes[routeID] {
            manualRoutes[routeID] = (id, route.target)
        }
        park(tab)
        workspace?.onCreate(tab, tab.parentID)
        workspace?.onChange(tab)
    }

    package func park(_ tab: AgentBrowserTabState) {
        guard !tab.isClosed, let root = parkingWindow.contentView else { return }
        tab.view.removeFromSuperview()
        tab.view.autoresizingMask = []
        tab.view.isHidden = false
        root.addSubview(tab.view)
    }

    /// All manual entry points use this Host-owned registry, including local UI.
    /// Each request creates a distinct page; navigation targets an explicit tab.
    package func openPaneBrowser(sessionName: String, paneID: String, url: URL? = nil) async throws -> AgentBrowserTabState {
        guard !closing, let resolveSourcePane else { throw ManualBrowserError.unavailable }
        try await ensureStarted()
        guard
            !closing, let runtime,
            runtime.responds(to: #selector(CXBrowserRuntime.openManualTab(route:url:completion:))) else {
            throw ManualBrowserError.unavailable
        }
        let destination: URL?
        if let url {
            guard let normalized = BrowserWebURL.normalized(url) else {
                throw ManualBrowserError.creation("Only HTTP and HTTPS links without embedded usernames or passwords can open in the Host browser.")
            }
            destination = normalized
        } else {
            destination = nil
        }
        let pane = try await resolveSourcePane(sessionName, paneID)
        try Task.checkCancellation()
        let tab = try await createPaneTab(pane)
        try Task.checkCancellation()
        guard !closing, !tab.isClosed else { throw ManualBrowserError.unavailable }
        let current = try await resolveSourcePane(sessionName, paneID)
        try Task.checkCancellation()
        guard !closing, !tab.isClosed else { throw ManualBrowserError.unavailable }
        updateRoute(tab, pane: current)
        if let destination, URL(string: tab.url).flatMap(BrowserWebURL.normalized) != destination {
            expireBrowserControls()
            guard remoteControls[tab.id] == nil else {
                throw ManualBrowserError.creation("This browser tab is controlled by a Viewer. Release control before navigating it.")
            }
            tab.requestsInitialAddressFocus = false
            runtime.navigateTab(tab.identifier, url: destination.absoluteString)
        }
        return tab
    }

    package func renameManualTabs(in workspace: AgentBrowserWorkspace, from old: ManualBrowserTarget, to new: ManualBrowserTarget) {
        if old.hostID == nil {
            renameHostSession(from: old.sessionName, to: new.sessionName)
            return
        }
        for (id, route) in manualRoutes where route.target == old && (old.hostID == nil || route.workspaceID == workspace.id) {
            manualRoutes[id] = (route.workspaceID, new)
        }
        for tab in tabs.values where tab.manualTarget == old && (old.hostID == nil || tab.workspaceID == workspace.id) {
            tab.manualTarget = new
            tab.sessionName = new.sessionName
        }
        publishBrowserTabs()
    }

    private func renameHostSession(from old: String, to new: String) {
        for (id, route) in manualRoutes where route.target.hostID == nil && route.target.sessionName == old {
            manualRoutes[id] = (route.workspaceID, ManualBrowserTarget(sessionName: new))
        }
        for tab in tabs.values where tab.manualTarget?.hostID == nil && tab.sessionName == old {
            tab.sessionName = new
            if tab.manualTarget != nil {
                tab.manualTarget = ManualBrowserTarget(sessionName: new)
            }
        }
        publishBrowserTabs()
    }

    package func updateBrowserRoutes(_ panes: [PaneInfo]) {
        for tab in tabs.values {
            if
                let grant = tab.grant, let session = tab.resourceSessionID,
                !panes.contains(where: { pane in
                    (tab.grantAgentID.map { pane.workspaceIdentity?.paneID == $0.paneID } ?? (pane.paneId == grant.agent.paneID)) && pane.workspaceIdentity?.sessionID == session
                }) {
                _ = runtime?.setAgentGrant?(nil, forTab: tab.identifier)
                tab.grant = nil
                tab.grantAgentID = nil
            }
        }
        for rename in RoomRenameMapping.detect(from: routePanes, to: panes) {
            renameHostSession(from: rename.oldName, to: rename.newName)
        }
        routePanes = panes
        for tab in tabs.values where tab.manualTarget?.hostID == nil {
            guard let pane = sourcePane(for: tab, in: panes) else {
                if tab.sourceAgentID != nil, tab.paneID != nil {
                    tab.paneID = nil
                    publishBrowserTabs()
                }
                continue
            }
            updateRoute(tab, pane: pane)
        }
    }

    private func updateRoute(_ tab: AgentBrowserTabState, pane: PaneInfo) {
        guard tab.sessionName != pane.sessionName || tab.windowID != pane.windowId || tab.paneID != pane.paneId else {
            movePresentation(tab, to: displayWorkspace(for: tab, pane: pane))
            return
        }
        let changesSession = tab.sessionName != pane.sessionName
        if changesSession {
            detachingTabs.insert(tab.identifier)
            workspaces[tab.workspaceID]?.onDetach(tab)
            detachingTabs.remove(tab.identifier)
        }
        tab.paneID = pane.paneId
        tab.sessionName = pane.sessionName
        tab.windowID = pane.windowId
        if tab.manualTarget != nil {
            tab.manualTarget = ManualBrowserTarget(sessionName: pane.sessionName)
            if let routeID = tab.manualRouteID, let route = manualRoutes[routeID] {
                manualRoutes[routeID] = (route.workspaceID, ManualBrowserTarget(sessionName: pane.sessionName))
            }
        }
        if changesSession {
            tab.workspaceID = workspaces.values.first { $0.acceptsPane(pane) }?.id ?? parkingID
            if let workspace = workspaces[tab.workspaceID] {
                workspace.onCreate(tab, tab.parentID)
            } else {
                park(tab)
            }
        }
        workspaces[tab.workspaceID]?.onChange(tab)
        publishBrowserTabs()
    }

    package func unregister(_ workspace: AgentBrowserWorkspace) {
        guard workspaces.removeValue(forKey: workspace.id) === workspace else { return }
        manualRoutes = manualRoutes.filter { $0.value.workspaceID != workspace.id || $0.value.target.hostID == nil }
        let ownedTabs = tabs.values.filter { $0.workspaceID == workspace.id }
        for tab in ownedTabs {
            if tab.manualTarget?.hostID == nil {
                detachingTabs.insert(tab.identifier)
                workspace.onDetach(tab)
                detachingTabs.remove(tab.identifier)
                tab.workspaceID = parkingID
                park(tab)
                continue
            }
            // Native close callbacks arrive later, after this workspace is no
            // longer registered. Retire the UI state now, otherwise a reused
            // SwiftUI workspace retains blank, already-closed browser tabs.
            tabs.removeValue(forKey: tab.identifier)
            tab.isClosed = true
            workspace.onClose(tab)
            runtime?.closeTab(tab.identifier)
        }
        reconcileWorkspaces()
    }

    public func resolveBrowserProcess(_ pid: Int32, completion: @escaping ([String: String]?, String?) -> Void) {
        Task { @MainActor [weak self] in
            guard let self, !self.closing, let resolvePane = self.resolvePane else {
                completion(nil, "CtrlX browser host is not ready.")
                return
            }
            do {
                let pane = try await resolvePane(pid)
                let candidates = self.workspaces.values.filter { $0.window != nil && $0.acceptsPane(pane) }
                let workspaceID = candidates.sorted { $0.id.uuidString < $1.id.uuidString }.first?.id ?? self.parkingID
                var route = [
                    "workspace": workspaceID.uuidString,
                    "pane": pane.paneId,
                    "session": pane.sessionName,
                    "window": pane.windowId,
                ]
                if let id = self.agentIDForPane(pane.paneId) {
                    route["sourceHostID"] = id.hostID.uuidString
                    route["sourcePaneUUID"] = id.paneID.uuidString
                }
                completion(route, nil)
            } catch { completion(nil, error.localizedDescription) }
        }
    }

    public func resolveBrowserAgentIdentity(_ pid: Int32, completion: @escaping ([String: String]?) -> Void) {
        Task { @MainActor [weak self] in
            @Dependency(SimulatorSystemClient.self) var system
            guard let self, !closing, let owner = try? system.inspect(pid).owner else { completion(nil)
                return
            }
            let identity = await resolveResourceIdentity?(owner)
            guard !closing, (try? system.inspect(pid).owner) == owner else { completion(nil)
                return
            }
            completion(identity.map { ["key": $0.key, "session": $0.authorizationSessionID.uuidString] })
        }
    }

    public func browserContainer(forRoute route: [String: String]) -> NSView? {
        guard !closing, route["session"] != nil, let root = parkingWindow.contentView else { return nil }
        // CEF requires a real native parent at creation. SwiftUI reparents this
        // SAME view into the selected tab on the next update; no new browser.
        let container = NSView(frame: root.bounds)
        container.autoresizingMask = []
        root.addSubview(container)
        return container
    }

    public func browserTabCreated(_ identifier: String, view: NSView, route: [String: String], owner: String, parent: String?) {
        guard
            let routedWorkspaceID = route["workspace"].flatMap(UUID.init(uuidString:)),
            let id = UUID(uuidString: identifier) else {
            runtime?.closeTab(identifier)
            return
        }
        let manualRouteID = route["manualRoute"]
        let registeredRoute = manualRouteID.flatMap { manualRoutes[$0] }
        let manualTarget = owner.isEmpty ? registeredRoute?.target : nil
        guard !closing, manualTarget != nil || (!owner.isEmpty && route["pane"] != nil) else {
            runtime?.closeTab(identifier)
            return
        }
        let paneID = parent.flatMap { tabs[$0]?.paneID } ?? route["pane"]
        let resourceSessionID = parent.flatMap { tabs[$0]?.resourceSessionID } ?? route["resourceSession"].flatMap(UUID.init(uuidString:))
        let sourceRoomID = parent.flatMap { tabs[$0]?.sourceRoomID } ?? route["sourceRoom"].flatMap(UUID.init(uuidString:))
        guard paneID?.isEmpty == false || (owner.isEmpty && resourceSessionID != nil) else { runtime?.closeTab(identifier)
            return
        }
        let workspaceID = parent.flatMap { tabs[$0]?.workspaceID } ?? routedWorkspaceID
        let state = AgentBrowserTabState(
            id: id,
            identifier: identifier,
            view: view,
            workspaceID: workspaceID,
            paneID: paneID,
            owner: owner,
            service: self,
            manualTarget: manualTarget,
            manualRouteID: manualRouteID,
            resourceSessionID: resourceSessionID,
            sourceRoomID: sourceRoomID
        )
        state.sessionName = manualTarget?.sessionName ?? parent.flatMap { tabs[$0]?.sessionName } ?? route["session"] ?? ""
        state.sourceAgentID = parent.flatMap { tabs[$0]?.sourceAgentID }
        if state.sourceAgentID == nil, let host = route["sourceHostID"].flatMap(UUID.init(uuidString:)), let pane = route["sourcePaneUUID"].flatMap(UUID.init(uuidString:)) {
            state.sourceAgentID = .init(hostID: host, paneID: pane)
        }
        if state.sourceAgentID == nil, resourceSessionID == nil {
            state.sourceAgentID = paneID.flatMap(agentIDForPane)
        }
        state.sourceAgent = parent.flatMap { tabs[$0]?.sourceAgent } ?? (resourceSessionID == nil ? paneID.flatMap(imageTargetForPane) : nil)
        state.windowID = parent.flatMap { tabs[$0]?.windowID } ?? route["window"]
        state.parentID = parent.flatMap(UUID.init(uuidString:))
        state.isExtensionWindow = route["presentation"] == "extensionWindow"
        // Native Agent pages are created in the background without a selection
        // callback. Only human/extension pages need to consume that callback.
        state.suppressInitialSelection = (owner.isEmpty || state.isExtensionWindow)
            && ((parent == nil && route["remote"] == "true")
                || parent.flatMap { tabs[$0]?.isRemotelyControlled } == true)
        tabs[identifier] = state
        workspaces[workspaceID]?.onCreate(state, state.parentID)
        publishBrowserTabs()
    }

    public func browserTab(_ identifier: String, agentGrantCanWrite canWrite: NSNumber?) {
        guard let tab = tabs[identifier], tab.grant != nil else { return }
        if let canWrite {
            tab.grant?.canWrite = canWrite.boolValue
            if
                let process = runtime?.agentGrant?(forTab: identifier), let grant = tab.grant,
                let pid = process["pid"], let seconds = process["startSeconds"], let micros = process["startMicros"] {
                let owner = SimulatorOwner(pid: pid.int32Value, uid: getuid(), startSeconds: seconds.uint64Value, startMicros: micros.uint64Value)
                tab.grant = .init(agent: ResourceAgent(id: owner.key, title: grant.agent.title, paneID: grant.agent.paneID), canWrite: canWrite.boolValue)
            }
        } else {
            tab.grant = nil
        }
        publishBrowserTabs()
    }

    public func browserTabChanged(_ identifier: String, title: String, url: String, loading: Bool) {
        guard let tab = tabs[identifier] else { return }
        if tab.title != title {
            tab.title = title
        }
        if tab.url != url {
            tab.url = url
        }
        if tab.isLoading != loading {
            tab.isLoading = loading
        }
        workspaces[tab.workspaceID]?.onChange(tab)
        publishBrowserTabs()
    }

    public func browserTab(_ identifier: String, openWebStoreURL url: String, controlToken: String?, completion: @escaping (String?, String?) -> Void) {
        // The native callback checks that no native grant remains before sending
        // a local request. Clear its stale Swift lease before scheduling work.
        if controlToken == nil {
            releaseExtensionControl()
        }
        Task {
            do {
                guard let source = tabs[identifier], controlToken == nil || controlToken.flatMap(UUID.init(uuidString:)) != nil else {
                    throw RemoteBrowserError.message("The source browser is no longer available.")
                }
                let controlID = controlToken.flatMap(UUID.init(uuidString:))
                let opened = try await openExtensionStore(for: source, url: url, controlID: controlID)
                if let controlID, extensionControl?.lease.id == controlID {
                    extensionControl?.openedStoreTab = descriptor(opened)
                }
                completion(opened.identifier, nil)
            } catch { completion(nil, error.localizedDescription) }
        }
    }

    public func browserTabSelected(_ identifier: String) {
        guard let tab = tabs[identifier] else { return }
        if tab.suppressInitialSelection {
            tab.suppressInitialSelection = false
            return
        }
        guard !tab.isRemotelyControlled else { return }
        workspaces[tab.workspaceID]?.onSelect(tab)
    }

    public func browserTabClosed(_ identifier: String) {
        guard let tab = tabs.removeValue(forKey: identifier) else { return }
        if let routeID = tab.manualRouteID, !tabs.values.contains(where: { $0.manualRouteID == routeID }) {
            manualRoutes.removeValue(forKey: routeID)
        }
        tab.isClosed = true
        releaseBrowserControl(tab.id)
        workspaces[tab.workspaceID]?.onClose(tab)
        publishBrowserTabs()
    }

    public func browserTab(_ identifier: String, openExternalURL address: String, controlToken: String?) {
        guard
            !closing, let tab = tabs[identifier], !tab.isClosed,
            tab.manualTarget?.hostID == nil, let url = URL(string: address) else { return }
        // This callback is private to the native runtime. Recheck the Viewer
        // grant at the OS boundary, including expiry before its next sweep.
        let extensionLease = extensionControl.flatMap {
            $0.anchorID == tab.id || $0.pageID == tab.id ? $0.lease : nil
        }
        let lease = remoteControls[tab.id] ?? extensionLease
        if let controlToken {
            guard let lease, lease.id.uuidString == controlToken, lease.expires > .now else { return }
        } else if lease != nil {
            return
        }
        do {
            let name = try externalApplication.open(url)
            AppKitDiagnostics.shared.recordBrowserDiagnostic(["event": "external-application-opened", "tab": identifier, "scheme": url.scheme ?? "", "viewer": controlToken != nil])
            tab.externalApplicationNotice = BrowserExternalApplicationNotice(message: "Opened \(name) on the Host Mac.", isError: false)
        } catch {
            AppKitDiagnostics.shared.recordBrowserDiagnostic(["event": "external-application-failed", "tab": identifier, "scheme": url.scheme ?? "", "viewer": controlToken != nil])
            tab.externalApplicationNotice = BrowserExternalApplicationNotice(message: error.localizedDescription, isError: true)
        }
        publishBrowserTabs()
    }

    public func browserTab(_ identifier: String, networkPermissionChanged permission: [String: Any]?) {
        guard let tab = tabs[identifier], !tab.isClosed else { return }
        if let permission {
            guard
                let rawID = permission["id"] as? String, let id = UUID(uuidString: rawID),
                let origin = permission["origin"] as? String,
                let local = permission["localNetwork"] as? Bool,
                let loopback = permission["loopbackNetwork"] as? Bool else { return }
            tab.networkPermission = BrowserNetworkPermission(id: id, origin: origin, localNetwork: local, loopbackNetwork: loopback)
        } else {
            tab.networkPermission = nil
        }
        publishBrowserTabs()
    }

    package func respondToNetworkPermission(_ id: UUID, tab: AgentBrowserTabState, allow: Bool, controlID: UUID? = nil) async throws {
        guard
            !closing, !tab.isClosed, tabs[tab.identifier] === tab, tab.networkPermission?.id == id,
            let runtime, runtime.responds(to: #selector(CXBrowserRuntime.respond(toNetworkPermission:forTab:allow:controlToken:completion:))) else {
            throw RemoteBrowserError.message("The permission request is no longer available.")
        }
        if let controlID {
            guard let lease = remoteControls[tab.id], lease.id == controlID, lease.expires > .now else {
                throw RemoteBrowserError.message("Control expired. Take Control again.")
            }
        } else if tab.isRemotelyControlled || remoteControls[tab.id] != nil {
            throw RemoteBrowserError.message("Take Back Control before responding.")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            runtime.respond?(toNetworkPermission: id.uuidString, forTab: tab.identifier, allow: allow, controlToken: controlID?.uuidString) { error in
                if let error {
                    continuation.resume(throwing: RemoteBrowserError.message(error))
                } else {
                    continuation.resume()
                }
            }
        }
    }

    package func navigate(_ tab: AgentBrowserTabState, url: String) {
        runtime?.navigateTab(tab.identifier, url: url)
    }

    package func back(_ tab: AgentBrowserTabState) {
        runtime?.goBack(tab.identifier)
    }

    package func forward(_ tab: AgentBrowserTabState) {
        runtime?.goForward(tab.identifier)
    }

    package func reload(_ tab: AgentBrowserTabState) {
        runtime?.reloadTab(tab.identifier)
    }

    package func showDevTools(_ tab: AgentBrowserTabState) {
        guard !closing, !tab.isClosed, tabs[tab.identifier] === tab else { return }
        runtime?.showDevTools(tab.identifier)
    }

    package func openExtensionWindow(_ tab: AgentBrowserTabState) async throws -> AgentBrowserTabState {
        guard
            !closing, !tab.isClosed, !tab.isRemotelyControlled, tab.manualTarget?.hostID == nil, tabs[tab.identifier] === tab,
            let runtime, runtime.responds(to: #selector(CXBrowserRuntime.openExtensionWindow(forTab:completion:))) else {
            throw ManualBrowserError.creation("This page cannot open an extension window. Update the Host if this capability is unavailable.")
        }
        let identifier: String = try await withCheckedThrowingContinuation { continuation in
            runtime.openExtensionWindow?(forTab: tab.identifier) { identifier, error in
                if let error {
                    continuation.resume(throwing: ManualBrowserError.creation(error))
                } else if let identifier {
                    continuation.resume(returning: identifier)
                } else {
                    continuation.resume(throwing: ManualBrowserError.creation("Chromium did not return an extension window."))
                }
            }
        }
        guard !closing, let result = tabs[identifier], !result.isClosed, result.isExtensionWindow else {
            throw ManualBrowserError.creation("The extension window was closed before it could be opened.")
        }
        // Creating/selecting the associated workspace tab raises the main
        // window. Reveal Chromium after those callbacks have completed.
        showBrowserWindow(result)
        return result
    }

    package func showExtensionManager(_ tab: AgentBrowserTabState) async throws {
        guard
            !closing, !tab.isClosed, !tab.isRemotelyControlled, tab.manualTarget?.hostID == nil, tabs[tab.identifier] === tab,
            let runtime, runtime.responds(to: #selector(CXBrowserRuntime.showExtensionManager(forTab:completion:))) else {
            throw ManualBrowserError.creation("Extension management is unavailable for this page. Update the Host if needed.")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            runtime.showExtensionManager?(forTab: tab.identifier) { error in
                if let error {
                    continuation.resume(throwing: ManualBrowserError.creation(error))
                } else {
                    continuation.resume()
                }
            }
        }
    }

    package func showBrowserSettings(_ section: AgentBrowserSettingsSection) async throws {
        guard
            !closing,
            let runtime,
            runtime.responds(to: #selector(CXBrowserRuntime.showBrowserSettings(section:completion:))) else {
            throw ManualBrowserError.creation("Browser settings are unavailable. Update the Host if needed.")
        }
        let error: String? = await withCheckedContinuation { continuation in
            runtime.showBrowserSettings?(section: section.rawValue) { error in
                continuation.resume(returning: error)
            }
        }
        if let error {
            throw ManualBrowserError.creation(error)
        }
    }

    package func extensionRuntime(for tab: AgentBrowserTabState, controlID: UUID? = nil) throws -> any CXBrowserRuntime {
        if let controlID {
            guard
                let control = extensionControl, control.lease.id == controlID,
                control.anchorID == tab.id, control.lease.expires > .now else {
                throw RemoteBrowserError.message("Extension control expired. Take Control again.")
            }
        } else if extensionControl != nil || tab.isRemotelyControlled {
            throw RemoteBrowserError.message("A Viewer controls browser extensions. Take control back first.")
        }
        guard
            !closing, !tab.isClosed, tab.manualTarget?.hostID == nil,
            tabs[tab.identifier] === tab, let runtime,
            runtime.responds(to: #selector(CXBrowserRuntime.requestBrowserExtensions(forTab:request:completion:))) else {
            throw ManualBrowserError.creation("Extension management is unavailable for this page. Update the Host if needed.")
        }
        return runtime
    }

    package func showBrowserWindow(_ tab: AgentBrowserTabState) {
        guard
            !closing, !tab.isClosed, !tab.isRemotelyControlled, tab.manualTarget?.hostID == nil,
            tabs[tab.identifier] === tab, tab.isExtensionWindow else { return }
        runtime?.showBrowserWindow?(tab.identifier)
    }

    package func close(_ tab: AgentBrowserTabState) {
        guard !tab.isClosed, !detachingTabs.contains(tab.identifier) else { return }
        runtime?.closeTab(tab.identifier)
    }

    package func shutdown() async {
        closing = true
        releaseExtensionControl()
        await extensionCleanupTask?.value
        extensionCleanupTask = nil
        publishTask?.cancel()
        publishTask = nil
        controlExpiryTask?.cancel()
        controlExpiryTask = nil
        for id in browserAudioStreams.keys {
            stopBrowserAudio(id)
        }
        browserAudioRevisions.removeAll()
        remoteControls.removeAll()
        guard let runtime else { return }
        runtime.beginShutdown()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !runtime.finishShutdown() {
            guard ContinuousClock.now < deadline else {
                logger.error("Chromium shutdown timed out; leaving framework loaded until process exit.")
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        self.runtime = nil
        tabs.removeAll()
        manualRoutes.removeAll()
    }

    package func openResourceBrowser(session: ResourceRoom, url: URL? = nil, sourceRoomID: UUID? = nil) async throws -> AgentBrowserTabState {
        if let url, !BrowserWebURL.isSupported(url) {
            throw ManualBrowserError.creation("Only HTTP and HTTPS links without embedded usernames or passwords can open in the Host browser.")
        }
        try await ensureStarted()
        let tab = try await createManualTab(sessionName: session.name, pane: nil, resourceSessionID: session.id, sourceRoomID: sourceRoomID)
        tab.requestsInitialAddressFocus = url == nil
        runtime?.navigateTab(tab.identifier, url: (url ?? BrowserWebURL.homepage).absoluteString)
        return tab
    }

    package func updateResourceRooms(_ sessions: [ResourceRoom]) {
        for tab in tabs.values {
            guard let id = tab.resourceSessionID, let session = sessions.first(where: { $0.id == id }) else { continue }
            if tab.sessionName != session.name {
                tab.sessionName = session.name
                tab.manualTarget = ManualBrowserTarget(sessionName: session.name)
                if let route = tab.manualRouteID, let previous = manualRoutes[route] {
                    manualRoutes[route] = (previous.workspaceID, ManualBrowserTarget(sessionName: session.name))
                }
                workspaces[tab.workspaceID]?.onChange(tab)
            }
        }
        reconcileWorkspaces()
    }

    package func closeResourceRoom(_ id: UUID, including tabIDs: Set<UUID> = []) {
        for tab in Array(tabs.values) where tab.resourceSessionID == id || tabIDs.contains(tab.id) {
            runtime?.closeTab(tab.identifier)
        }
    }

    private func createPaneTab(_ pane: PaneInfo) async throws -> AgentBrowserTabState {
        try await createManualTab(sessionName: pane.sessionName, pane: pane, resourceSessionID: nil, sourceRoomID: nil)
    }

    private func createManualTab(
        sessionName: String,
        pane: PaneInfo?,
        resourceSessionID: UUID?,
        sourceRoomID: UUID?
    ) async throws -> AgentBrowserTabState {
        guard !closing, let runtime else { throw ManualBrowserError.unavailable }
        let workspaceID = (pane.flatMap { pane in workspaces.values.first { $0.acceptsPane(pane) } }
            ?? workspaces.values.first { $0.acceptsTab == nil && $0.acceptsSession(sessionName) })?.id ?? parkingID
        let target = ManualBrowserTarget(sessionName: sessionName)
        let routeID = UUID().uuidString
        manualRoutes[routeID] = (workspaceID, target)
        var route = target.route(workspaceID: workspaceID)
        route["pane"] = pane?.paneId
        route["window"] = pane?.windowId
        route["resourceSession"] = resourceSessionID?.uuidString
        route["sourceRoom"] = sourceRoomID?.uuidString
        route["manualRoute"] = routeID
        route["remote"] = "true"
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                runtime.openManualTab(route: route, url: "about:blank") { error in
                    if let error {
                        continuation.resume(throwing: ManualBrowserError.creation(error))
                    } else {
                        continuation.resume()
                    }
                }
            }
            guard let tab = tabs.values.first(where: { $0.manualRouteID == routeID && $0.parentID == nil }) else {
                throw ManualBrowserError.creation("The browser page was closed while opening.")
            }
            return tab
        } catch {
            manualRoutes.removeValue(forKey: routeID)
            throw error
        }
    }
}

private enum ManualBrowserError: LocalizedError {
    case unavailable
    case creation(String)

    package var errorDescription: String? {
        switch self {
        case .unavailable: "Host Chromium is unavailable. Restart the updated CtrlX app."
        case let .creation(message): message
        }
    }
}

@MainActor
final package class AgentBrowserWorkspace {
    package let id = UUID()
    package weak var window: NSWindow?
    package var acceptsPane: (PaneInfo) -> Bool = { _ in false }
    package var acceptsTab: ((AgentBrowserTabState) -> Bool)?
    package var acceptsSession: (String) -> Bool = { _ in false }
    package var onCreate: (AgentBrowserTabState, UUID?) -> Void = { _, _ in }
    package var onChange: (AgentBrowserTabState) -> Void = { _ in }
    package var onSelect: (AgentBrowserTabState) -> Void = { _ in }
    package var onClose: (AgentBrowserTabState) -> Void = { _ in }
    package var onDetach: (AgentBrowserTabState) -> Void = { _ in }

    package init() { }
}

@MainActor @Observable
final package class AgentBrowserTabState {
    package let id: UUID
    package let identifier: String
    package let view: NSView
    package var workspaceID: UUID
    package var paneID: String?
    package var sourceAgentID: AgentID?
    package var grantAgentID: AgentID?
    package let resourceSessionID: UUID?
    package let sourceRoomID: UUID?
    package var grant: ResourceTabGrant?
    package let owner: String
    package let service: AgentBrowserService
    package var manualTarget: ManualBrowserTarget?
    package let manualRouteID: String?
    package var requestsInitialAddressFocus: Bool
    package var title = "Agent Browser"
    package var url = "about:blank"
    package var isLoading = false
    package var isClosed = false
    package var sessionName = ""
    package var windowID: String?
    package var parentID: UUID?
    package var suppressInitialSelection = false
    package var isRemotelyControlled = false
    package var isExtensionWindow = false
    package var sourceAgent: AgentImageTarget?
    package var externalApplicationNotice: BrowserExternalApplicationNotice?
    package var networkPermission: BrowserNetworkPermission?
    package var downloads: [BrowserDownloadItem] = []

    package init(
        id: UUID,
        identifier: String,
        view: NSView,
        workspaceID: UUID,
        paneID: String?,
        owner: String,
        service: AgentBrowserService,
        manualTarget: ManualBrowserTarget? = nil,
        manualRouteID: String? = nil,
        resourceSessionID: UUID? = nil,
        sourceRoomID: UUID? = nil
    ) {
        self.id = id
        self.identifier = identifier
        self.view = view
        self.workspaceID = workspaceID
        self.paneID = paneID
        self.resourceSessionID = resourceSessionID
        self.sourceRoomID = sourceRoomID
        self.owner = owner
        self.service = service
        self.manualTarget = manualTarget
        self.manualRouteID = manualRouteID
        self.requestsInitialAddressFocus = manualTarget != nil
    }
}

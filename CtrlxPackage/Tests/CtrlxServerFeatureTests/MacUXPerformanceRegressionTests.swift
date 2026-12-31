import AppKit
import ConcurrencyExtras
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Observable
final private class LiveRoomTelemetryState {
    var title = "Initial Title"
    var cpuPercent = 12
}

@MainActor
@Observable
final private class SidebarVisibilityBox {
    var columnVisibility: NavigationSplitViewVisibility = .all
}

@MainActor
@Suite("Mac UX Performance & Floating Panel Drag Regressions", .serialized)
struct MacUXPerformanceRegressionTests {
    final private class KeyTestWindow: NSWindow {
        override var isKeyWindow: Bool {
            true
        }

        override var canBecomeKey: Bool {
            true
        }
    }

    final private class RecordingDragPanel: NSPanel {
        var performDragEvents: [NSEvent] = []

        override var canBecomeKey: Bool {
            true
        }

        override var canBecomeMain: Bool {
            false
        }

        override func performDrag(with event: NSEvent) {
            performDragEvents.append(event)
        }
    }

    @MainActor
    final private class ManualAsyncGate {
        private var continuations: [CheckedContinuation<Void, Never>] = []
        private var released = false
        private(set) var arrivalCount = 0

        func wait() async {
            arrivalCount += 1
            if released {
                return
            }
            await withCheckedContinuation { continuation in
                continuations.append(continuation)
            }
        }

        func releaseNext() {
            guard !continuations.isEmpty else { return }
            continuations.removeFirst().resume()
        }

        func releaseAll() {
            released = true
            let pending = continuations
            continuations.removeAll()
            for continuation in pending {
                continuation.resume()
            }
        }
    }

    private struct FakeRoom: Identifiable {
        let id: String
        let sessionName: String
        let roomID: UUID
    }

    private func makePNG(seed: UInt32, size: Int = 64) throws -> RoomNoteImage {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: size,
            pixelsHigh: size,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let bytes = try #require(bitmap.bitmapData)
        var state: UInt32 = seed
        for index in 0..<(bitmap.bytesPerRow * bitmap.pixelsHigh) {
            state = state &* 1_664_525 &+ 1_013_904_223
            bytes[index] = index % 4 == 3 ? 255 : UInt8(truncatingIfNeeded: state >> 24)
        }
        return try .init(data: #require(bitmap.representation(using: .png, properties: [:])), format: .png)
    }

    private func findDragViews(in view: NSView?) -> [FloatingPanelDragArea.DragNSView] {
        guard let view else { return [] }
        var result: [FloatingPanelDragArea.DragNSView] = []
        if let drag = view as? FloatingPanelDragArea.DragNSView {
            result.append(drag)
        }
        for subview in view.subviews {
            result.append(contentsOf: findDragViews(in: subview))
        }
        return result
    }

    private func findElements(identifier: String, in root: Any) -> [NSObject] {
        var visited = Set<ObjectIdentifier>()
        var matches: [NSObject] = []
        findElements(identifier: identifier, in: root, visited: &visited, matches: &matches)
        return matches
    }

    private func findElements(identifier: String, in root: Any, visited: inout Set<ObjectIdentifier>, matches: inout [NSObject]) {
        guard let node = root as? NSObject, visited.insert(ObjectIdentifier(node)).inserted else { return }
        let idSel = NSSelectorFromString("accessibilityIdentifier")
        if node.responds(to: idSel), (node.perform(idSel)?.takeUnretainedValue() as? String) == identifier {
            matches.append(node)
        }
        let childrenSel = NSSelectorFromString("accessibilityChildren")
        if node.responds(to: childrenSel), let children = node.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
            for child in children {
                findElements(identifier: identifier, in: child, visited: &visited, matches: &matches)
            }
        }
        if let view = node as? NSView {
            for subview in view.subviews {
                findElements(identifier: identifier, in: subview, visited: &visited, matches: &matches)
            }
        }
    }

    private func findElement(identifier: String, in root: Any) -> NSObject? {
        findElements(identifier: identifier, in: root).first
    }

    private func press(_ node: NSObject) -> Bool {
        let sel = NSSelectorFromString("accessibilityPerformPress")
        guard node.responds(to: sel), let method = node.method(for: sel) else { return false }
        return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, sel)
    }

    // MARK: - 1. Sidebar Rooms <-> Workflows Switching

    @Test("MainSidebarColumn isolates outer body, avoids NSWindow.toolbar churn, preserves Workflows state and filters inline")
    func sidebarSwitchingKeepsToolbarStableAndPreservesState() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Review", content: .init(text: "Audit changes"))
            let defA = AgentWorkflowDefinitionSummary(AgentWorkflowDefinition(name: "Release Gate", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id))
            let defB = AgentWorkflowDefinitionSummary(AgentWorkflowDefinition(name: "Nightly Sync", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id))
            let rooms = (0..<20).map { FakeRoom(id: "room-\($0)", sessionName: "room-\($0)", roomID: UUID()) }

            @MainActor
            final class Probe {
                var outerBodyEvals = 0
                var roomsRowEvals = 0
                var defFetches = 0
                var runFetches = 0
                var connected = true
            }
            let probe = Probe()

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { probe.connected }, supported: { true }) { request in
                if !probe.connected {
                    throw AgentWorkflowError("Offline")
                }
                var reply = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    probe.defFetches += 1
                    reply.definitions = .init(items: [defA, defB], nextOffset: nil)
                case .runs:
                    probe.runFetches += 1
                    reply.runs = .init(items: [], nextOffset: nil)
                default:
                    break
                }
                return reply
            }

            let coordinator = AppCoordinator()
            coordinator.mainSidebarTab = .rooms
            coordinator.workflowNavigation.openHost(route: "local")

            struct OuterShell: View {
                let coordinator: AppCoordinator
                let rooms: [FakeRoom]
                let endpoint: AgentWorkflowEndpoint
                let probe: Probe
                @State private var selection: SidebarRoomSelection? = .local(sessionName: "room-0")
                @State private var visibility: NavigationSplitViewVisibility = .all

                var body: some View {
                    probe.outerBodyEvals += 1
                    return NavigationSplitView(columnVisibility: $visibility) {
                        MainSidebarColumn(
                            coordinator: coordinator,
                            workflowSummary: { WorkflowEntrySummary(statuses: []) },
                            ensureWorkflowsRoute: {
                                if coordinator.workflowNavigation.path.isEmpty {
                                    coordinator.workflowNavigation.openHost(route: "local", source: .userSelection)
                                }
                            },
                            rooms: {
                                List(selection: $selection) {
                                    RoomReorderableRows(
                                        sessions: rooms,
                                        sessionName: \.sessionName,
                                        selection: { .local(sessionName: $0.sessionName) },
                                        roomID: { $0.roomID },
                                        onMove: { _, _ in },
                                        rowBackground: { _ in nil },
                                        isSelected: { selection == .local(sessionName: $0.sessionName) }
                                    ) { room in
                                        probe.roomsRowEvals += 1
                                        return Text(room.sessionName)
                                    }
                                }
                                .listStyle(.sidebar)
                            },
                            workflows: {
                                AgentWorkflowSidebarListView(
                                    endpoints: { [endpoint] },
                                    openAgent: { _, _ in },
                                    navigation: coordinator.workflowNavigation,
                                    isActive: { coordinator.mainSidebarTab == .workflows }
                                )
                            }
                        )
                    } detail: {
                        Text("Workbench")
                    }
                    .toolbar {
                        ToolbarItem(id: "t1") { Button("Orbie") { } }
                        ToolbarItem(id: "t2") { Button("Dashboard") { } }
                    }
                }
            }

            let host = NSHostingView(rootView: OuterShell(
                coordinator: coordinator,
                rooms: rooms,
                endpoint: endpoint,
                probe: probe
            ).environment(\.scenePhase, .active))
            let window = KeyTestWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 1_100, height: 720),
                styleMask: [.titled, .resizable, .closable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            // Lazy-mount guarantee: Workflows does not fetch while user remains in Rooms.
            #expect(probe.defFetches == 0)
            let baselineToolbarCount = window.toolbar?.items.count ?? -1
            probe.outerBodyEvals = 0
            probe.roomsRowEvals = 0

            for _ in 0..<4 {
                coordinator.mainSidebarTab = .workflows
                for _ in 0..<6 {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(15))
                }
                #expect((window.toolbar?.items.count ?? -1) == baselineToolbarCount)

                coordinator.mainSidebarTab = .rooms
                for _ in 0..<4 {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(15))
                }
                #expect((window.toolbar?.items.count ?? -1) == baselineToolbarCount)
            }

            // Switching tabs must never invalidate the enclosing split view, rebuild room rows, or re-fetch fresh workflow data.
            #expect(probe.outerBodyEvals == 0)
            #expect(probe.roomsRowEvals == 0)
            #expect(probe.defFetches == 1)
            #expect(probe.runFetches == 1)

            // Verify inline sidebar search exists without touching NSWindow.toolbar.
            coordinator.mainSidebarTab = .workflows
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(findElement(identifier: "workflow-sidebar-search", in: window) != nil)
            #expect((window.toolbar?.items.count ?? -1) == baselineToolbarCount)

            // Switching back to Rooms hides Workflows from accessibility and off-screen hit-testing.
            coordinator.mainSidebarTab = .rooms
            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(findElement(identifier: "workflow-sidebar-search", in: window) == nil)
            let sidebarHit = host.hitTest(NSPoint(x: 70, y: 650))
            #expect(!(sidebarHit is NSTextField) && !(sidebarHit is NSTextView))
        }
    }

    @Test("Rooms offline banner in MainSidebarColumn keeps window minHeight bounded across tab switches and sidebar toggles")
    func sidebarRoomsOfflineBannerKeepsWindowMinHeightBounded() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in throw WorkspaceRoomError(code: .unavailable, message: "Offline") },
                create: { _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Offline") },
                update: { _, _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Offline") },
                delete: { _, _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Offline") },
                assignMember: { _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Offline") },
                reorder: { _, _ in throw WorkspaceRoomError(code: .unavailable, message: "Offline") }
            )
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let coordinator = AppCoordinator()
            coordinator.workspaceRoomStore.configureSource(
                .relayAccount(
                    accountID: "acct-offline-repro",
                    auth: RelayRoomsAuthContext(server: "https://relay.example.com")
                )
            )
            #expect(coordinator.workspaceRoomStore.offlineReadOnlyBannerText != nil)

            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Review", content: .init(text: "Check"))
            let definition = AgentWorkflowDefinitionSummary(
                AgentWorkflowDefinition(name: "Bugfix", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            )
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var reply = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    reply.definitions = .init(items: [definition], nextOffset: nil)
                case .runs:
                    reply.runs = .init(items: [], nextOffset: nil)
                default:
                    break
                }
                return reply
            }
            coordinator.mainSidebarTab = .rooms
            coordinator.workflowNavigation.openHost(route: "local")

            let visibilityBox = SidebarVisibilityBox()
            let sidebarVisibilityState = MainSidebarVisibilityState()

            struct RoomsSidebarShell: View {
                let coordinator: AppCoordinator
                let visibilityBox: SidebarVisibilityBox
                let sidebarVisibilityState: MainSidebarVisibilityState
                let endpoint: AgentWorkflowEndpoint

                var body: some View {
                    @Bindable var visibilityBox = visibilityBox
                    NavigationStack {
                        VStack(spacing: 0) {
                            NavigationSplitView(columnVisibility: $visibilityBox.columnVisibility) {
                                MainSidebarColumn(
                                    coordinator: coordinator,
                                    visibilityState: sidebarVisibilityState,
                                    workflowSummary: { WorkflowEntrySummary(statuses: []) },
                                    ensureWorkflowsRoute: {
                                        if coordinator.workflowNavigation.path.isEmpty {
                                            coordinator.workflowNavigation.openHost(route: "local", source: .userSelection)
                                        }
                                    },
                                    rooms: {
                                        List {
                                            MacWorkspaceRoomsSection(
                                                onOpenNotes: { _, _ in },
                                                onSelectRoom: { coordinator.activeWorkspaceMode = .room($0) }
                                            )
                                            Text("ctrlx")
                                        }
                                        .listStyle(.sidebar)
                                        .frame(minWidth: 200)
                                    },
                                    workflows: {
                                        AgentWorkflowSidebarListView(
                                            endpoints: { [endpoint] },
                                            openAgent: { _, _ in },
                                            navigation: coordinator.workflowNavigation,
                                            isActive: {
                                                sidebarVisibilityState.isVisible && coordinator.mainSidebarTab == .workflows
                                            }
                                        )
                                    }
                                )
                            } detail: {
                                VStack(spacing: 0) {
                                    Text("Tab Bar").frame(maxWidth: .infinity).padding(6)
                                    Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                                    Text("Status Bar").frame(maxWidth: .infinity).padding(6)
                                }
                            }
                            .navigationSplitViewStyle(.balanced)
                            .onChange(of: visibilityBox.columnVisibility, initial: true) { _, newValue in
                                sidebarVisibilityState.isVisible = newValue != .detailOnly
                            }
                        }
                    }
                    .environment(coordinator)
                    .environment(coordinator.settings)
                    .environment(coordinator.tmuxService)
                    .environment(coordinator.windowManager)
                    .environment(coordinator.workspaceRoomStore)
                }
            }

            let host = NSHostingView(rootView: RoomsSidebarShell(
                coordinator: coordinator,
                visibilityBox: visibilityBox,
                sidebarVisibilityState: sidebarVisibilityState,
                endpoint: endpoint
            ))
            let initialHeight: CGFloat = 720
            let window = KeyTestWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 1_100, height: initialHeight),
                styleMask: [.titled, .resizable, .closable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            @MainActor
            func settle(iterations: Int = 8) async throws {
                for _ in 0..<iterations {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(20))
                }
            }

            try await settle(iterations: 12)
            let baselineHeight = window.frame.height
            #expect(window.minSize.height < 400)

            let bannerNodes = findElements(identifier: "rooms-offline-readonly-banner", in: window)
            #expect(!bannerNodes.isEmpty)
            let frameSel = NSSelectorFromString("accessibilityFrame")
            let maxBannerHeight = bannerNodes.compactMap { node -> CGFloat? in
                guard
                    node.responds(to: frameSel),
                    let rect = node.value(forKey: "accessibilityFrame") as? NSRect else {
                    return nil
                }
                return rect.height
            }.max()
            let unwrappedBannerHeight = try #require(maxBannerHeight)
            // Multi-line banner must still wrap cleanly (not collapsed to a single truncated line).
            #expect(unwrappedBannerHeight > 28)
            #expect(unwrappedBannerHeight < 160)
            #expect(window.minSize.height < 400)
            #expect(window.frame.height == baselineHeight)

            // Switch to Workflows (Rooms stays mounted off-screen in MainSidebarColumn's ZStack),
            // then collapse and re-expand the sidebar.
            coordinator.mainSidebarTab = .workflows
            try await settle()
            #expect(window.minSize.height < 400)
            #expect(window.frame.height == baselineHeight)

            visibilityBox.columnVisibility = .detailOnly
            try await settle()
            #expect(window.minSize.height < 400)
            #expect(window.frame.height == baselineHeight)

            visibilityBox.columnVisibility = .all
            try await settle(iterations: 10)
            #expect(window.minSize.height < 400)
            #expect(window.frame.height == baselineHeight)
        }
    }

    @Test("F03: High-frequency room title and telemetry updates stay isolated from MainSidebarColumn outer body")
    func sidebarLiveRoomUpdatesStayIsolatedFromOuterBody() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let liveState = LiveRoomTelemetryState()
            let coordinator = AppCoordinator()
            coordinator.mainSidebarTab = .rooms

            @MainActor
            final class EvalProbe {
                var outerBodyEvals = 0
                var roomsScopeEvals = 0
                var workflowsScopeEvals = 0
            }
            let probe = EvalProbe()

            struct IsolatedShell: View {
                let coordinator: AppCoordinator
                let liveState: LiveRoomTelemetryState
                let probe: EvalProbe
                @State private var visibility: NavigationSplitViewVisibility = .all

                var body: some View {
                    probe.outerBodyEvals += 1
                    return NavigationSplitView(columnVisibility: $visibility) {
                        MainSidebarColumn(
                            coordinator: coordinator,
                            workflowSummary: { WorkflowEntrySummary(statuses: []) },
                            ensureWorkflowsRoute: { },
                            rooms: {
                                probe.roomsScopeEvals += 1
                                return List {
                                    Text("\(liveState.title) · CPU \(liveState.cpuPercent)%")
                                        .accessibilityIdentifier("live-room-telemetry-row")
                                }
                                .listStyle(.sidebar)
                            },
                            workflows: {
                                probe.workflowsScopeEvals += 1
                                return List {
                                    Text("Workflows Stub")
                                }
                            }
                        )
                    } detail: {
                        Text("Detail")
                    }
                }
            }

            let host = NSHostingView(rootView: IsolatedShell(coordinator: coordinator, liveState: liveState, probe: probe))
            let window = KeyTestWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 960, height: 640),
                styleMask: [.titled, .resizable, .closable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            probe.outerBodyEvals = 0
            let roomsBeforeUpdates = probe.roomsScopeEvals

            // Rapid terminal title + telemetry churn while Rooms is active must not re-evaluate OuterShell.
            for index in 1...5 {
                liveState.title = "Build Step \(index)"
                liveState.cpuPercent = 20 + index * 10
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(probe.outerBodyEvals == 0)
            #expect(probe.roomsScopeEvals > roomsBeforeUpdates)

            // Switch to Workflows and mutate live room state again -> neither OuterShell nor Workflows re-evaluates.
            coordinator.mainSidebarTab = .workflows
            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            let wfBeforeUpdates = probe.workflowsScopeEvals
            for index in 6...10 {
                liveState.title = "Background Step \(index)"
                liveState.cpuPercent = 30 + index
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(probe.outerBodyEvals == 0)
            #expect(probe.workflowsScopeEvals == wfBeforeUpdates)
        }
    }

    @Test("F01: Rapidly re-entering Workflows during an unwinding cancelled refresh immediately retries without 5s stall")
    func workflowsRapidReentryDuringCancellingRefreshRetriesImmediately() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Audit", content: .init(text: "Check"))
            let def = AgentWorkflowDefinitionSummary(AgentWorkflowDefinition(name: "Fast Recovery Gate", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id))
            let firstFetchGate = ManualAsyncGate()
            let defCalls = LockIsolated(0)

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var reply = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    let callNumber = defCalls.withValue { count -> Int in
                        count += 1
                        return count
                    }
                    if callNumber == 1 {
                        // Intentionally ignore task cancellation to simulate slow/non-cancellable RPC unwind.
                        await firstFetchGate.wait()
                    }
                    reply.definitions = .init(items: [def], nextOffset: nil)
                case .runs:
                    reply.runs = .init(items: [], nextOffset: nil)
                default:
                    break
                }
                return reply
            }

            let coordinator = AppCoordinator()
            coordinator.mainSidebarTab = .rooms
            coordinator.workflowNavigation.openHost(route: "local")

            let host = NSHostingView(rootView: MainSidebarColumn(
                coordinator: coordinator,
                workflowSummary: { WorkflowEntrySummary(statuses: []) },
                ensureWorkflowsRoute: { },
                rooms: { Text("Rooms") },
                workflows: {
                    AgentWorkflowSidebarListView(
                        endpoints: { [endpoint] },
                        openAgent: { _, _ in },
                        navigation: coordinator.workflowNavigation,
                        isActive: { coordinator.mainSidebarTab == .workflows }
                    )
                }
            ).environment(\.scenePhase, .active))
            let window = KeyTestWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 320, height: 640),
                styleMask: [.titled, .resizable, .closable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer {
                firstFetchGate.releaseAll()
                window.contentView = nil
                window.close()
            }

            // 1. Enter Workflows -> first refresh starts and blocks inside endpoint.
            coordinator.mainSidebarTab = .workflows
            for _ in 0..<40 where firstFetchGate.arrivalCount == 0 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(firstFetchGate.arrivalCount == 1)

            // 2. Switch to Rooms (cancelling old polling task), then rapidly switch back BEFORE request #1 unwinds.
            coordinator.mainSidebarTab = .rooms
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            coordinator.mainSidebarTab = .workflows
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }

            // 3. Release request #1 -> second refresh must launch immediately (well under the 5s polling sleep).
            let releasedAt = ContinuousClock.now
            firstFetchGate.releaseAll()
            var loadedRow = false
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                if findElement(identifier: "workflow-open-configuration-\(def.id)", in: window) != nil {
                    loadedRow = true
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            let recoveryElapsed = releasedAt.duration(to: .now)
            #expect(defCalls.value >= 2)
            #expect(loadedRow)
            #expect(recoveryElapsed < .seconds(1))
        }
    }

    @Test("F02: Duplicate completion while hidden in Rooms does not pop editor sheet, while active Workflows still opens it")
    func hiddenWorkflowsDuplicateDoesNotPopEditorOverRooms() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Plan", content: .init(text: "Draft"))
            let fullDef = AgentWorkflowDefinition(name: "Deploy Flow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            let summary = AgentWorkflowDefinitionSummary(fullDef)
            let duplicateGate = ManualAsyncGate()

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var reply = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    reply.definitions = .init(items: [summary], nextOffset: nil)
                case .runs:
                    reply.runs = .init(items: [], nextOffset: nil)
                case .definition:
                    await duplicateGate.wait()
                    reply.definition = fullDef
                default:
                    break
                }
                return reply
            }

            let coordinator = AppCoordinator()
            coordinator.mainSidebarTab = .workflows
            coordinator.workflowNavigation.openHost(route: "local")

            let host = NSHostingView(rootView: MainSidebarColumn(
                coordinator: coordinator,
                workflowSummary: { WorkflowEntrySummary(statuses: []) },
                ensureWorkflowsRoute: { },
                rooms: { Text("Rooms") },
                workflows: {
                    AgentWorkflowSidebarListView(
                        endpoints: { [endpoint] },
                        openAgent: { _, _ in },
                        navigation: coordinator.workflowNavigation,
                        isActive: { coordinator.mainSidebarTab == .workflows }
                    )
                }
            ).environment(\.scenePhase, .active))
            let window = KeyTestWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 520, height: 640),
                styleMask: [.titled, .resizable, .closable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer {
                duplicateGate.releaseAll()
                for sheet in window.sheets {
                    window.endSheet(sheet)
                }
                window.contentView = nil
                window.close()
            }

            // Wait for configuration row + duplicate button to mount.
            var duplicateBtn: NSObject?
            for _ in 0..<50 {
                host.layoutSubtreeIfNeeded()
                if let btn = findElement(identifier: "workflow-duplicate-\(summary.id)", in: window) {
                    duplicateBtn = btn
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            let firstDupButton = try #require(duplicateBtn)

            // 1. Trigger Duplicate, then switch to Rooms BEFORE response arrives.
            #expect(press(firstDupButton))
            for _ in 0..<30 where duplicateGate.arrivalCount < 1 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(duplicateGate.arrivalCount == 1)

            coordinator.mainSidebarTab = .rooms
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            duplicateGate.releaseNext()
            for _ in 0..<12 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            // Late completion must NOT pop an editor sheet over Rooms.
            #expect(window.sheets.isEmpty)

            // 2. Preserved path: switch back to Workflows and Duplicate while staying active -> opens editor sheet.
            coordinator.mainSidebarTab = .workflows
            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            let secondDupButton = try #require(findElement(identifier: "workflow-duplicate-\(summary.id)", in: window))
            #expect(press(secondDupButton))
            for _ in 0..<30 where duplicateGate.arrivalCount < 2 {
                try await Task.sleep(for: .milliseconds(10))
            }
            duplicateGate.releaseNext()
            var openedEditor = false
            for _ in 0..<40 {
                host.layoutSubtreeIfNeeded()
                if !window.sheets.isEmpty {
                    openedEditor = true
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(openedEditor)
        }
    }

    @Test("F02: Collapsing sidebar while Workflows stays selected blocks late duplicate sheet/bringToFront and resumes when expanded")
    func collapsedWorkflowsSidebarBlocksLateDuplicateAndResumesOnExpand() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Plan", content: .init(text: "Draft"))
            let fullDef = AgentWorkflowDefinition(name: "Collapsed Sidebar Flow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            let summary = AgentWorkflowDefinitionSummary(fullDef)
            let duplicateGate = ManualAsyncGate()

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var reply = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    reply.definitions = .init(items: [summary], nextOffset: nil)
                case .runs:
                    reply.runs = .init(items: [], nextOffset: nil)
                case .definition:
                    await duplicateGate.wait()
                    reply.definition = fullDef
                default:
                    break
                }
                return reply
            }

            let coordinator = AppCoordinator()
            let sidebarVisibility = MainSidebarVisibilityState()
            coordinator.mainSidebarTab = .workflows
            coordinator.workflowNavigation.openHost(route: "local")

            struct CollapsibleShell: View {
                let coordinator: AppCoordinator
                let sidebarVisibility: MainSidebarVisibilityState
                let endpoint: AgentWorkflowEndpoint
                @State private var visibility: NavigationSplitViewVisibility = .all

                var body: some View {
                    NavigationSplitView(columnVisibility: $visibility) {
                        MainSidebarColumn(
                            coordinator: coordinator,
                            visibilityState: sidebarVisibility,
                            workflowSummary: { WorkflowEntrySummary(statuses: []) },
                            ensureWorkflowsRoute: { },
                            rooms: { Text("Rooms") },
                            workflows: {
                                AgentWorkflowSidebarListView(
                                    endpoints: { [endpoint] },
                                    openAgent: { _, _ in },
                                    navigation: coordinator.workflowNavigation,
                                    isActive: { [coordinator, sidebarVisibility] in
                                        sidebarVisibility.isVisible && coordinator.mainSidebarTab == .workflows
                                    }
                                )
                            }
                        )
                    } detail: {
                        Text("Workbench")
                    }
                    .onChange(of: visibility, initial: true) { _, newValue in
                        let visible = newValue != .detailOnly
                        if sidebarVisibility.isVisible != visible {
                            sidebarVisibility.isVisible = visible
                        }
                    }
                    .onChange(of: sidebarVisibility.isVisible) { _, visible in
                        let target: NavigationSplitViewVisibility = visible ? .all : .detailOnly
                        if visibility != target {
                            visibility = target
                        }
                    }
                }
            }

            let host = NSHostingView(rootView: CollapsibleShell(
                coordinator: coordinator,
                sidebarVisibility: sidebarVisibility,
                endpoint: endpoint
            ).environment(\.scenePhase, .active))
            let window = KeyTestWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 920, height: 640),
                styleMask: [.titled, .resizable, .closable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer {
                duplicateGate.releaseAll()
                for sheet in window.sheets {
                    window.endSheet(sheet)
                }
                window.contentView = nil
                window.close()
            }

            var duplicateBtn: NSObject?
            for _ in 0..<50 {
                host.layoutSubtreeIfNeeded()
                if let btn = findElement(identifier: "workflow-duplicate-\(summary.id)", in: window) {
                    duplicateBtn = btn
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            let firstDupButton = try #require(duplicateBtn)

            // 1. Trigger Duplicate, then collapse the entire sidebar while keeping mainSidebarTab == .workflows.
            #expect(press(firstDupButton))
            for _ in 0..<30 where duplicateGate.arrivalCount < 1 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(duplicateGate.arrivalCount == 1)

            sidebarVisibility.isVisible = false
            #expect(coordinator.mainSidebarTab == .workflows)
            let tokenBefore = coordinator.workflowNavigation.detailPresentationRequestToken
            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }

            duplicateGate.releaseNext()
            for _ in 0..<12 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(window.sheets.isEmpty)
            #expect(coordinator.workflowNavigation.detailPresentationRequestToken == tokenBefore)

            // 2. Preserved path: expand sidebar again and Duplicate while visible -> editor opens normally.
            sidebarVisibility.isVisible = true
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            let secondDupButton = try #require(findElement(identifier: "workflow-duplicate-\(summary.id)", in: window))
            #expect(press(secondDupButton))
            for _ in 0..<30 where duplicateGate.arrivalCount < 2 {
                try await Task.sleep(for: .milliseconds(10))
            }
            duplicateGate.releaseNext()
            var openedEditor = false
            for _ in 0..<40 {
                host.layoutSubtreeIfNeeded()
                if !window.sheets.isEmpty {
                    openedEditor = true
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(openedEditor)
        }
    }

    @Test("F07: Delayed delete rejection while hidden survives re-entry refresh and can be dismissed; delayed success removes run cleanly")
    func hiddenWorkflowsDeleteRejectionPreservedAcrossReentryRefreshAndSuccessClears() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Audit", content: .init(text: "Review"))
            let fullDef = AgentWorkflowDefinition(name: "Delete Guard Flow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            let summary = AgentWorkflowDefinitionSummary(fullDef)

            var rejectedRunModel = AgentWorkflowRun(
                definition: fullDef,
                instances: [],
                createdAt: Date(timeIntervalSince1970: 1_700_000_200),
                authorizationExpiresAt: Date(timeIntervalSince1970: 1_700_003_600)
            )
            rejectedRunModel.status = .completed
            let rejectedRun = AgentWorkflowRunSummary(rejectedRunModel)

            var deletableRunModel = AgentWorkflowRun(
                definition: fullDef,
                instances: [],
                createdAt: Date(timeIntervalSince1970: 1_700_000_100),
                authorizationExpiresAt: Date(timeIntervalSince1970: 1_700_003_600)
            )
            deletableRunModel.status = .completed
            let deletableRun = AgentWorkflowRunSummary(deletableRunModel)

            let deleteGate = ManualAsyncGate()
            let runsState = LockIsolated<[AgentWorkflowRunSummary]>([rejectedRun, deletableRun])
            let runFetches = LockIsolated(0)
            let rejectionReason = "This execution is referenced by an Orbie task. Archive the task to hide it; its execution history is retained."

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var reply = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    reply.definitions = .init(items: [summary], nextOffset: nil)
                case .runs:
                    runFetches.withValue { $0 += 1 }
                    reply.runs = .init(items: runsState.value, nextOffset: nil)
                case let .deleteRun(id, _):
                    await deleteGate.wait()
                    if id == rejectedRun.id {
                        throw AgentWorkflowError(rejectionReason)
                    }
                    runsState.withValue { $0.removeAll { $0.id == id } }
                default:
                    break
                }
                return reply
            }

            let coordinator = AppCoordinator()
            let sidebarVisibility = MainSidebarVisibilityState()
            coordinator.mainSidebarTab = .workflows
            coordinator.workflowNavigation.openHost(route: "local")

            let host = NSHostingView(rootView: MainSidebarColumn(
                coordinator: coordinator,
                visibilityState: sidebarVisibility,
                workflowSummary: { WorkflowEntrySummary(statuses: []) },
                ensureWorkflowsRoute: { },
                rooms: { Text("Rooms") },
                workflows: {
                    AgentWorkflowSidebarListView(
                        endpoints: { [endpoint] },
                        openAgent: { _, _ in },
                        navigation: coordinator.workflowNavigation,
                        isActive: { [coordinator, sidebarVisibility] in
                            sidebarVisibility.isVisible && coordinator.mainSidebarTab == .workflows
                        }
                    )
                }
            ).environment(\.scenePhase, .active))
            let window = KeyTestWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 420, height: 640),
                styleMask: [.titled, .resizable, .closable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer {
                deleteGate.releaseAll()
                window.contentView = nil
                window.close()
            }

            // Wait for initial runs to load.
            var rejectDeleteBtn: NSObject?
            for _ in 0..<50 {
                host.layoutSubtreeIfNeeded()
                if let btn = findElement(identifier: "workflow-delete-run-\(rejectedRun.id)", in: window) {
                    rejectDeleteBtn = btn
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            let firstDeleteBtn = try #require(rejectDeleteBtn)

            // 1. Confirm delete on rejectedRun, then immediately switch to Rooms before Host rejects.
            #expect(press(firstDeleteBtn))
            var confirmBtn: NSObject?
            for _ in 0..<30 {
                host.layoutSubtreeIfNeeded()
                if let btn = findElement(identifier: "workflow-confirm-delete-run", in: window) {
                    confirmBtn = btn
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            let requiredConfirmBtn = try #require(confirmBtn)
            _ = press(requiredConfirmBtn)
            for _ in 0..<30 where deleteGate.arrivalCount < 1 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(deleteGate.arrivalCount == 1)

            let fetchesBeforeHide = runFetches.value
            coordinator.mainSidebarTab = .rooms
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            deleteGate.releaseNext()
            try await Task.sleep(for: .milliseconds(60))

            // 2. Return to Workflows within 5s -> must refresh immediately AND preserve the deletion error after refresh succeeds.
            coordinator.mainSidebarTab = .workflows
            var errorNode: NSObject?
            for _ in 0..<50 {
                host.layoutSubtreeIfNeeded()
                if runFetches.value > fetchesBeforeHide, let node = findElement(identifier: "workflow-delete-error", in: window) {
                    errorNode = node
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            let surfacedError = try #require(errorNode)
            let valueSel = NSSelectorFromString("accessibilityValue")
            let surfacedText = surfacedError.responds(to: valueSel) ? (surfacedError.perform(valueSel)?.takeUnretainedValue() as? String) : nil
            #expect(surfacedText?.contains("referenced by an Orbie task") == true)
            #expect(runFetches.value > fetchesBeforeHide)

            // Dismissing clears the banner cleanly.
            let dismissBtn = try #require(findElement(identifier: "workflow-delete-error-dismiss", in: window))
            #expect(press(dismissBtn))
            for _ in 0..<20 where findElement(identifier: "workflow-delete-error", in: window) != nil {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(findElement(identifier: "workflow-delete-error", in: window) == nil)

            // 2b. Delayed rejection while sidebar is collapsed (.detailOnly + .workflows) also preserves error across expand refresh.
            let collapsedDeleteBtn = try #require(findElement(identifier: "workflow-delete-run-\(rejectedRun.id)", in: window))
            #expect(press(collapsedDeleteBtn))
            var confirmCollapsedBtn: NSObject?
            for _ in 0..<30 {
                host.layoutSubtreeIfNeeded()
                if let btn = findElement(identifier: "workflow-confirm-delete-run", in: window) {
                    confirmCollapsedBtn = btn
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            let requiredConfirmCollapsedBtn = try #require(confirmCollapsedBtn)
            _ = press(requiredConfirmCollapsedBtn)
            for _ in 0..<30 where deleteGate.arrivalCount < 2 {
                try await Task.sleep(for: .milliseconds(10))
            }
            let fetchesBeforeCollapse = runFetches.value
            sidebarVisibility.isVisible = false
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            deleteGate.releaseNext()
            try await Task.sleep(for: .milliseconds(60))

            sidebarVisibility.isVisible = true
            var collapsedErrorNode: NSObject?
            for _ in 0..<50 {
                host.layoutSubtreeIfNeeded()
                if runFetches.value > fetchesBeforeCollapse, let node = findElement(identifier: "workflow-delete-error", in: window) {
                    collapsedErrorNode = node
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(collapsedErrorNode != nil)
            #expect(runFetches.value > fetchesBeforeCollapse)

            // 3. Delayed success while hidden in Rooms removes the run cleanly without showing an error.
            let okDeleteBtn = try #require(findElement(identifier: "workflow-delete-run-\(deletableRun.id)", in: window))
            #expect(press(okDeleteBtn))
            var confirmSuccessBtn: NSObject?
            for _ in 0..<30 {
                host.layoutSubtreeIfNeeded()
                if let btn = findElement(identifier: "workflow-confirm-delete-run", in: window) {
                    confirmSuccessBtn = btn
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            let requiredConfirmSuccessBtn = try #require(confirmSuccessBtn)
            _ = press(requiredConfirmSuccessBtn)
            for _ in 0..<30 where deleteGate.arrivalCount < 3 {
                try await Task.sleep(for: .milliseconds(10))
            }
            coordinator.mainSidebarTab = .rooms
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            deleteGate.releaseNext()
            try await Task.sleep(for: .milliseconds(60))

            coordinator.mainSidebarTab = .workflows
            for _ in 0..<20 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(findElement(identifier: "workflow-delete-error", in: window) == nil)
            #expect(findElement(identifier: "workflow-open-run-\(deletableRun.id)", in: window) == nil)
            #expect(findElement(identifier: "workflow-open-run-\(rejectedRun.id)", in: window) != nil)
        }
    }

    // MARK: - 2. Notes Fragment Cache, Atomic Batch Save & Fast Close

    @Test("AgentNotesStore caches unchanged rich note JSON fragments losslessly and commits batch edits atomically")
    func notesFragmentCacheAndAtomicBatchSave() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-notes-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agent-notes.json")

        let stageCount = LockIsolated(0)
        let baseStorage = RoomNotesStorageClient.fileBacked(url: file)
        let baseStage = try #require(baseStorage.stage)
        let countingStorage = RoomNotesStorageClient(
            load: baseStorage.load,
            save: baseStorage.save,
            stage: { data in
                stageCount.withValue { $0 += 1 }
                return try baseStage(data)
            }
        )

        let img1 = try makePNG(seed: 11, size: 64)
        let img2 = try makePNG(seed: 22, size: 64)
        let roomA = RoomNoteScope(hostID: nil, roomID: UUID())
        let roomB = RoomNoteScope(hostID: nil, roomID: UUID())
        let richNoteID = UUID()
        let batchNoteID = UUID()
        let reminder = try #require(RoomNoteDate(year: 2_026, month: 12, day: 31))

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = countingStorage
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore()
            _ = try await store.applyAsync(
                .saveContent(id: richNoteID, content: .init(blocks: [.text("Rich Room A"), .image(img1), .image(img2)]), expectedContent: nil),
                for: roomA
            )
            let beforeBatchStages = stageCount.value
            // Combined content + reminder date save executes in a single atomic disk write.
            _ = try await store.applyBatchAsync([
                .save(id: batchNoteID, text: "Combined text and date", expectedText: nil),
                .setReminderDate(id: batchNoteID, date: reminder, expectedDate: nil),
            ], for: roomB)
            #expect(stageCount.value == beforeBatchStages + 1)

            // Failed second operation rolls back the entire batch with 0 disk writes.
            let staleDate = try #require(RoomNoteDate(year: 2_025, month: 1, day: 1))
            let beforeFailedStages = stageCount.value
            await #expect(throws: AgentNotesStore.NoteError.self) {
                _ = try await store.applyBatchAsync([
                    .save(id: batchNoteID, text: "Should roll back", expectedText: "Combined text and date"),
                    .setReminderDate(id: batchNoteID, date: nil, expectedDate: staleDate),
                ], for: roomB)
            }
            #expect(stageCount.value == beforeFailedStages)
            #expect(store.notes(for: roomB).first?.text == "Combined text and date")
            #expect(store.notes(for: roomB).first?.reminderDate == reminder)
        }

        // Reload from disk into a fresh store to prove cached-fragment JSON is 100% lossless.
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = baseStorage
        } operation: {
            let reloaded = AgentNotesStore()
            #expect(reloaded.issue == nil)
            let loadedRich = try #require(reloaded.notes(for: roomA).first { $0.id == richNoteID })
            #expect(loadedRich.content.blocks == [.text("Rich Room A"), .image(img1), .image(img2)])
            let loadedBatch = try #require(reloaded.notes(for: roomB).first { $0.id == batchNoteID })
            #expect(loadedBatch.text == "Combined text and date")
            #expect(loadedBatch.reminderDate == reminder)
        }
    }

    @Test("Notes save-and-close dismisses without 200ms sleep, preserves ENOSPC failure contract, and refreshes deferred list on return")
    func notesFastCloseAndDeferredCollectionReload() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore()
            let scope = RoomNoteScope(hostID: nil, roomID: UUID())
            _ = try store.save("Existing note", for: scope)

            let parent = KeyTestWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 700),
                styleMask: [.titled, .resizable, .closable],
                backing: .buffered,
                defer: false
            )
            parent.isReleasedWhenClosed = false
            parent.orderBack(nil)
            defer { parent.close() }

            let failMutations = LockIsolated(false)
            let lastMutationCompletedAt = LockIsolated<ContinuousClock.Instant?>(nil)
            let baseAccess = store.access(for: scope)
            let access = RoomNotesAccess(
                revision: baseAccess.revision,
                isAvailable: baseAccess.isAvailable,
                cachedCatalog: baseAccess.cachedCatalog,
                invalidateCatalog: baseAccess.invalidateCatalog,
                update: baseAccess.update,
                load: { op in
                    if failMutations.value, op.isMutation {
                        throw POSIXError(.ENOSPC)
                    }
                    let result = try await baseAccess.load(op)
                    if op.isMutation {
                        lastMutationCompletedAt.setValue(.now)
                    }
                    return result
                },
                loadBatch: baseAccess.loadBatch.map { batch in
                    { ops in
                        if failMutations.value, ops.contains(where: \.isMutation) {
                            throw POSIXError(.ENOSPC)
                        }
                        let result = try await batch(ops)
                        if ops.contains(where: \.isMutation) {
                            lastMutationCompletedAt.setValue(.now)
                        }
                        return result
                    }
                },
                content: baseAccess.content,
                thumbnail: baseAccess.thumbnail,
                perform: baseAccess.perform
            )

            let controller = AgentNotesPanelController()
            controller.attach(to: parent)
            // Mount list first so hidden collection view stays alive during editing.
            await controller.show(scope: scope, access: access, title: "Fast Close Room", newNote: false)
            let panel = try #require(controller.window)
            defer { controller.dismiss() }

            for _ in 0..<25 {
                panel.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }

            // Enter new note editor and simulate ENOSPC failure on close -> must stay open.
            await controller.show(scope: scope, access: access, title: "Fast Close Room", newNote: true)
            var textView: AgentNoteNativeTextView?
            for _ in 0..<40 {
                panel.contentView?.layoutSubtreeIfNeeded()
                if let tv = findTextView(panel.contentView) {
                    textView = tv
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let editor = try #require(textView)
            editor.insertText("Draft surviving ENOSPC", replacementRange: NSRange(location: 0, length: 0))
            try await Task.sleep(for: .milliseconds(15))

            failMutations.setValue(true)
            _ = controller.windowShouldClose(panel)
            try await Task.sleep(for: .milliseconds(80))
            #expect(panel.isVisible)
            #expect(editor.string == "Draft surviving ENOSPC")

            // Recover disk and save-close -> panel hides right after save commits without the removed 200ms sleep.
            failMutations.setValue(false)
            lastMutationCompletedAt.setValue(nil)
            _ = controller.windowShouldClose(panel)
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(800))
            while panel.isVisible, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let hiddenAt = ContinuousClock.now
            let savedAt = try #require(lastMutationCompletedAt.value)
            let postSaveCloseLag = savedAt.duration(to: hiddenAt)
            #expect(!panel.isVisible)
            #expect(postSaveCloseLag < .milliseconds(120))
            #expect(store.notes(for: scope).contains { $0.text == "Draft surviving ENOSPC" })

            // Reopen list and confirm deferred collection reload shows the newly saved note.
            await controller.show(scope: scope, access: access, title: "Fast Close Room", newNote: false)
            let savedID = try #require(store.notes(for: scope).first { $0.text == "Draft surviving ENOSPC" }?.id)
            var foundCard = false
            for _ in 0..<40 {
                panel.contentView?.layoutSubtreeIfNeeded()
                if findElement(identifier: "agent-note-open-\(savedID)", in: panel) != nil {
                    foundCard = true
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(foundCard)
        }
    }

    // MARK: - 3 & 4. Native Floating Panel Hardware Config & Drag Hit-Testing (Notes + Archived Agents)

    @Test("Notes panel uses native opaque titled hardware-shadow config and routes header drag to performDrag while keeping buttons clickable")
    func notesPanelNativeHardwareDragAndButtons() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore()
            let scope = RoomNoteScope(hostID: nil, roomID: UUID())
            _ = try store.save("Drag check", for: scope)

            let parent = KeyTestWindow(
                contentRect: .init(x: 100, y: 100, width: 1_000, height: 700),
                styleMask: [.titled, .resizable, .closable],
                backing: .buffered,
                defer: false
            )
            parent.isReleasedWhenClosed = false
            parent.orderBack(nil)
            defer { parent.close() }

            // 1. Verify production default panel configuration uses native titled opaque hardware shadow.
            let defaultController = AgentNotesPanelController()
            defaultController.attach(to: parent)
            await defaultController.show(scope: scope, access: store.access(for: scope), title: "Notes Room", newNote: false)
            let defaultPanel = try #require(defaultController.window)
            #expect(defaultPanel.styleMask.contains(.titled))
            #expect(defaultPanel.styleMask.contains(.fullSizeContentView))
            #expect(defaultPanel.styleMask.contains(.nonactivatingPanel))
            #expect(defaultPanel.styleMask.contains(.resizable))
            #expect(defaultPanel.isOpaque)
            #expect(defaultPanel.hasShadow)
            #expect(defaultPanel.titleVisibility == .hidden)
            #expect(defaultPanel.titlebarAppearsTransparent)
            #expect(defaultPanel.standardWindowButton(.closeButton)?.isHidden == true)
            defaultController.dismiss()

            // 2. Verify header drag hits FloatingPanelDragArea and invokes NSWindow.performDrag(with:).
            var recordedPanel: RecordingDragPanel?
            let dragController = AgentNotesPanelController { frame in
                let p = RecordingDragPanel(contentRect: frame, styleMask: FloatingUtilityPanelStyle.styleMask, backing: .buffered, defer: false)
                recordedPanel = p
                return p
            }
            dragController.attach(to: parent)
            await dragController.show(scope: scope, access: store.access(for: scope), title: "Notes Room", newNote: false)
            let panel = try #require(recordedPanel)
            defer { dragController.dismiss() }

            for _ in 0..<25 {
                panel.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }

            let dragViews = findDragViews(in: panel.contentView)
            let dragView = try #require(dragViews.first)
            #expect(dragView.mouseDownCanMoveWindow)
            #expect(dragView.acceptsFirstMouse(for: nil))

            let centerInWindow = dragView.convert(NSPoint(x: dragView.bounds.midX, y: dragView.bounds.midY), to: nil)
            let hit = panel.contentView?.hitTest(centerInWindow)
            #expect(hit === dragView)
            #expect(panel.isMovable)

            let mouseDown = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: centerInWindow,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
            hit?.mouseDown(with: mouseDown)
            #expect(panel.performDragEvents.count == 1)
            #expect(panel.performDragEvents.first === mouseDown)

            // Header Close button remains pressable and closes the panel.
            let closeBtn = try #require(findElement(identifier: "agent-note-close", in: panel))
            #expect(press(closeBtn))
            for _ in 0..<30 where panel.isVisible {
                panel.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!panel.isVisible)
        }
    }

    @Test("Archived Agents panel supports native AppKit header dragging via performDrag while keeping buttons clickable")
    func archivedAgentsPanelNativeDragAndButtons() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        let parent = KeyTestWindow(
            contentRect: .init(x: 100, y: 100, width: 1_000, height: 700),
            styleMask: [.titled, .resizable, .closable],
            backing: .buffered,
            defer: false
        )
        parent.isReleasedWhenClosed = false
        parent.orderBack(nil)
        defer { parent.close() }

        let scope = RoomNoteScope(hostID: nil, roomID: UUID())
        let refreshCalls = LockIsolated(0)
        let pageRevision = UUID()
        let access = ArchivedAgentsAccess(
            revision: { pageRevision },
            cachedPage: { nil },
            list: { offset, _ in
                refreshCalls.withValue { $0 += 1 }
                return ArchivedAgentsPage(revision: pageRevision, entries: [], offset: offset, totalCount: 0, hasMore: false)
            },
            setPinned: { _, _ in nil },
            setNote: { _, _ in nil },
            delete: { _ in },
            resume: { _, _ in throw CancellationError() },
            fork: { _, _ in throw CancellationError() }
        )

        // 1. Verify production default ArchivedAgentsPanelController configuration.
        let defaultController = ArchivedAgentsPanelController()
        defaultController.attach(to: parent)
        defaultController.show(scope: scope, access: access, title: "Archived Room", onLaunched: { _ in })
        let defaultPanel = try #require(defaultController.window)
        #expect(defaultPanel.styleMask.contains(.titled))
        #expect(defaultPanel.styleMask.contains(.fullSizeContentView))
        #expect(defaultPanel.styleMask.contains(.nonactivatingPanel))
        #expect(defaultPanel.styleMask.contains(.resizable))
        #expect(defaultPanel.isOpaque)
        #expect(defaultPanel.hasShadow)
        #expect(defaultPanel.isMovable)
        defaultController.dismiss()

        // 2. Verify header drag forwards mouseDown to native NSWindow.performDrag(with:).
        var recordedPanel: RecordingDragPanel?
        let dragController = ArchivedAgentsPanelController { frame in
            let p = RecordingDragPanel(contentRect: frame, styleMask: FloatingUtilityPanelStyle.styleMask, backing: .buffered, defer: false)
            recordedPanel = p
            return p
        }
        dragController.attach(to: parent)
        dragController.show(scope: scope, access: access, title: "Archived Room", onLaunched: { _ in })
        let panel = try #require(recordedPanel)
        defer { dragController.dismiss() }

        for _ in 0..<25 {
            panel.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(15))
        }

        let dragView = try #require(findDragViews(in: panel.contentView).first)
        let centerInWindow = dragView.convert(NSPoint(x: dragView.bounds.midX, y: dragView.bounds.midY), to: nil)
        let hit = panel.contentView?.hitTest(centerInWindow)
        #expect(hit === dragView)
        #expect(panel.isMovable)

        let mouseDown = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: centerInWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))
        hit?.mouseDown(with: mouseDown)
        #expect(panel.performDragEvents.count == 1)
        #expect(panel.performDragEvents.first === mouseDown)

        // Verify Refresh & Close buttons still work above the drag surface.
        let beforeRefresh = refreshCalls.value
        let refreshBtn = try #require(findElement(identifier: "archived-agents-refresh", in: panel))
        #expect(press(refreshBtn))
        for _ in 0..<20 where refreshCalls.value == beforeRefresh {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(refreshCalls.value > beforeRefresh)

        let closeBtn = try #require(findElement(identifier: "archived-agents-close", in: panel))
        #expect(press(closeBtn))
        for _ in 0..<20 where panel.isVisible {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!panel.isVisible)
    }

    @Test("Titled fullSizeContentView utility panels isolate NSHostingView inside a container view and track resizes cleanly")
    func floatingUtilityPanelsWrapHostingViewInContainerAndTrackResizes() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            let parent = KeyTestWindow(
                contentRect: .init(x: 100, y: 100, width: 1_000, height: 700),
                styleMask: [.titled, .resizable, .closable],
                backing: .buffered,
                defer: false
            )
            parent.isReleasedWhenClosed = false
            parent.orderBack(nil)
            defer { parent.close() }

            let store = AgentNotesStore()
            let scope = RoomNoteScope(hostID: nil, roomID: UUID())

            // 1. Notes panel opened with newNote: false (0-note loading path that crashed with SIGTRAP)
            //    and newNote: true must wrap NSHostingView inside a container NSView so SwiftUI's
            //    windowDidLayout/updateAnimatedWindowSize cannot enter a +32pt titlebar growth loop.
            for newNote in [false, true] {
                let controller = AgentNotesPanelController()
                controller.attach(to: parent)
                await controller.show(scope: scope, access: store.access(for: scope), title: "Notes Room", newNote: newNote)
                let panel = try #require(controller.window)
                defer { controller.dismiss() }

                let contentView = try #require(panel.contentView)
                contentView.layoutSubtreeIfNeeded()
                #expect(!isHostingView(contentView))
                let hosting = try #require(findHostingView(in: contentView))
                #expect(hosting !== contentView)
                #expect(hosting.superview === contentView)
                #expect(hosting.frame == contentView.bounds)
                #expect(panel.frame.size == NSSize(width: 880, height: 600))

                // Verify shrinking and growing the panel keeps hosting pinned to contentView.bounds.
                let smaller = NSRect(x: panel.frame.origin.x, y: panel.frame.origin.y, width: 560, height: 420)
                panel.setFrame(smaller, display: true)
                contentView.layoutSubtreeIfNeeded()
                #expect(panel.frame.size == smaller.size)
                #expect(hosting.frame == contentView.bounds)

                let larger = NSRect(x: panel.frame.origin.x, y: panel.frame.origin.y, width: 920, height: 660)
                panel.setFrame(larger, display: true)
                contentView.layoutSubtreeIfNeeded()
                #expect(panel.frame.size == larger.size)
                #expect(hosting.frame == contentView.bounds)
            }

            // 2. Archived Agents panel shares FloatingUtilityPanelStyle and must uphold the same invariant.
            let archivedRevision = UUID()
            let archivedAccess = ArchivedAgentsAccess(
                revision: { archivedRevision },
                cachedPage: { nil },
                list: { offset, _ in
                    ArchivedAgentsPage(revision: archivedRevision, entries: [], offset: offset, totalCount: 0, hasMore: false)
                },
                setPinned: { _, _ in nil },
                setNote: { _, _ in nil },
                delete: { _ in },
                resume: { _, _ in throw CancellationError() },
                fork: { _, _ in throw CancellationError() }
            )
            let archivedController = ArchivedAgentsPanelController()
            archivedController.attach(to: parent)
            archivedController.show(scope: scope, access: archivedAccess, title: "Archived Room", onLaunched: { _ in })
            let archivedPanel = try #require(archivedController.window)
            defer { archivedController.dismiss() }

            let archivedContent = try #require(archivedPanel.contentView)
            archivedContent.layoutSubtreeIfNeeded()
            #expect(!isHostingView(archivedContent))
            let archivedHosting = try #require(findHostingView(in: archivedContent) as? NSHostingView<ArchivedAgentsView>)
            #expect(archivedHosting !== archivedContent)
            #expect(archivedHosting.sizingOptions == [])
            #expect(archivedHosting.safeAreaRegions == [])
            #expect(archivedHosting.frame == archivedContent.bounds)
            #expect(archivedPanel.frame.size == NSSize(width: 780, height: 620))

            let resizedArchived = NSRect(x: archivedPanel.frame.origin.x, y: archivedPanel.frame.origin.y, width: 640, height: 480)
            archivedPanel.setFrame(resizedArchived, display: true)
            archivedContent.layoutSubtreeIfNeeded()
            #expect(archivedPanel.frame.size == resizedArchived.size)
            #expect(archivedHosting.frame == archivedContent.bounds)
        }
    }

    private func isHostingView(_ view: NSView) -> Bool {
        NSStringFromClass(type(of: view)).contains("NSHostingView")
    }

    private func findHostingView(in view: NSView?) -> NSView? {
        guard let view else { return nil }
        for subview in view.subviews {
            if isHostingView(subview) {
                return subview
            }
            if let found = findHostingView(in: subview) {
                return found
            }
        }
        return nil
    }

    private func findTextView(_ view: NSView?) -> AgentNoteNativeTextView? {
        guard let view else { return nil }
        if let tv = view as? AgentNoteNativeTextView {
            return tv
        }
        for subview in view.subviews {
            if let found = findTextView(subview) {
                return found
            }
        }
        return nil
    }
}

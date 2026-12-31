@testable import CtrlxCore
import AppKit
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct TabTitleTruncationTests {
    private let longTitle = "case1d044d0727970179ecda878eb963b7d2"
    private let extraLongTitle = "case1d044d0727970179ecda878eb963b7d2-extra-suffix-9876543210"

    @Test
    func browserTabStripHelpTextFormatsAndDeduplicatesTitlesAndURLs() throws {
        let url = try #require(URL(string: "https://example.com/projects/ctrlx/pull/42"))

        let titled = BrowserTab(url: url, displayTitle: "Pull Request #42 · Very Long Title")
        #expect(titled.tabStripHelpText == "Pull Request #42 · Very Long Title\nhttps://example.com/projects/ctrlx/pull/42")

        var localTitled = titled
        localTitled.isViewerLocal = true
        #expect(localTitled.tabStripHelpText == "Pull Request #42 · Very Long Title · Local\nhttps://example.com/projects/ctrlx/pull/42")

        let hostTitled = BrowserTab(url: url, displayTitle: "Pull Request #42 · Host")
        #expect(hostTitled.tabStripHelpText == "Pull Request #42 · Host\nhttps://example.com/projects/ctrlx/pull/42")

        let titleMatchesURL = BrowserTab(url: url, displayTitle: url.absoluteString)
        #expect(titleMatchesURL.tabStripHelpText == url.absoluteString)

        var localTitleMatchesURL = titleMatchesURL
        localTitleMatchesURL.isViewerLocal = true
        #expect(localTitleMatchesURL.tabStripHelpText == "\(url.absoluteString) · Local")

        let hostTitleMatchesURL = BrowserTab(url: url, displayTitle: "\(url.absoluteString) · Host")
        #expect(hostTitleMatchesURL.tabStripHelpText == "\(url.absoluteString) · Host")

        let untitledWithHost = BrowserTab(url: url, displayTitle: nil)
        #expect(untitledWithHost.tabStripHelpText == url.absoluteString)

        var localUntitledWithHost = untitledWithHost
        localUntitledWithHost.isViewerLocal = true
        #expect(localUntitledWithHost.tabStripHelpText == "example.com · Local\n\(url.absoluteString)")

        let longHostlessURL = try #require(
            URL(string: "file:///Users/developer/workspaces/ctrlx/very/deep/directory/structure/index.html")
        )
        let untitledHostless = BrowserTab(url: longHostlessURL, displayTitle: "")
        #expect(untitledHostless.tabLabel.hasSuffix("…"))
        #expect(untitledHostless.tabStripHelpText == longHostlessURL.absoluteString)

        var localUntitledHostless = untitledHostless
        localUntitledHostless.isViewerLocal = true
        #expect(localUntitledHostless.tabStripHelpText == "\(longHostlessURL.absoluteString) · Local")

        var simulator = try BrowserTab(
            url: #require(URL(string: "about:blank")),
            displayTitle: "iPhone 16 Pro Max · Very Long Simulator Name"
        )
        simulator.isSimulator = true
        #expect(simulator.tabStripHelpText == "iPhone 16 Pro Max · Very Long Simulator Name")
        #expect(!simulator.tabStripHelpText.contains("about:blank"))
    }

    @Test
    func tabStripTitleTextShrinksShortTitlesAndTailTruncatesLongTitles() throws {
        let shortSize = fittingSize(of: TabStripTitleText("1"))
        let mediumSize = fittingSize(of: TabStripTitleText("zsh"))
        let longSize = fittingSize(of: TabStripTitleText(longTitle))
        let extraLongSize = fittingSize(of: TabStripTitleText(extraLongTitle))

        #expect(shortSize.width < 25)
        #expect(mediumSize.width < 45)
        #expect(longSize.width <= TabStripTitleStyle.maxWidth + 1)
        #expect(extraLongSize.width <= TabStripTitleStyle.maxWidth + 1)
        #expect(abs(longSize.width - extraLongSize.width) <= 1)

        // Tail truncation keeps identical prefixes pixel-identical while differing prefixes render differently.
        let longPNG = try renderViewPNG(TabStripTitleText(longTitle).foregroundStyle(.primary))
        let extraLongPNG = try renderViewPNG(TabStripTitleText(extraLongTitle).foregroundStyle(.primary))
        let differentPrefixPNG = try renderViewPNG(
            TabStripTitleText("different-prefix-012345678901234567890").foregroundStyle(.primary)
        )
        #expect(longPNG == extraLongPNG)
        #expect(longPNG != differentPrefixPNG)

        let shortLabel = fittingSize(of: TerminalWindowTabLabel(name: "1", hasAgent: false, attention: nil, progress: nil))
        let longLabel = fittingSize(of: TerminalWindowTabLabel(name: longTitle, hasAgent: true, attention: nil, progress: nil))
        let extraLongLabel = fittingSize(of: TerminalWindowTabLabel(name: extraLongTitle, hasAgent: true, attention: nil, progress: nil))

        #expect(shortLabel.width < 45)
        #expect(longLabel.width <= TabStripTitleStyle.maxWidth + 40)
        #expect(abs(longLabel.width - extraLongLabel.width) <= 1)
    }

    @Test
    func groupPopoverConstrainsLongTabTitlesWithoutExpandingContainer() {
        let longTab = TerminalWindowTabLabel(name: extraLongTitle, hasAgent: true, attention: nil, progress: nil)
        let popoverContent = ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                longTab
            }
            .padding(6)
        }
        .frame(minWidth: 190)
        .frame(height: 51)
        .fixedSize(horizontal: true, vertical: false)

        let size = fittingSize(of: popoverContent)
        #expect(size.width >= 190)
        #expect(size.width <= TabStripTitleStyle.maxWidth + 80)
    }

    @Test
    func localTabBarConstrainsTitlesPreservesTooltipsAndTracksDynamicUpdates() throws {
        let fixture = Fixture()
        let shortWindow = makeLocalWindow(index: 0, name: "1")
        let longWindow = makeLocalWindow(index: 1, name: longTitle)
        let fileTab = OpenFileTab(
            path: "/repo/\(longTitle).swift",
            directoryPath: "/repo",
            isDirectory: false
        )
        let dirID = UUID()
        let dirTab = OpenFileTab(
            id: dirID,
            path: "/repo/initial-very-long-directory-name-0123456789",
            directoryPath: "/repo/initial-very-long-directory-name-0123456789",
            isDirectory: true
        )
        let directoryState = FileBrowserTab(id: dirID, path: dirTab.path)
        let browserURL = try #require(URL(string: "https://example.com/docs/very-long-page"))
        let browserTab = BrowserTab(url: browserURL, displayTitle: "Very Long Browser Page Title · Host")
        var simulatorTab = try BrowserTab(
            url: #require(URL(string: "about:blank")),
            displayTitle: "iPhone 16 Pro · Very Long Simulator Title"
        )
        simulatorTab.isSimulator = true

        fixture.tabs.openFileTabs = [fileTab, dirTab]
        fixture.tabs.directoryTabs[dirID] = directoryState
        fixture.tabs.openBrowserTabs = [browserTab, simulatorTab]
        fixture.tabs.rightSide = [.browser(browserTab.id)]
        fixture.tabs.selectedRight = .browser(browserTab.id)
        fixture.windows = [shortWindow, longWindow]
        fixture.selectedWindow = longWindow

        let hosted = hostInWindow(width: 1_800, height: 48) {
            LocalBarFixtureView(fixture: fixture)
        }
        defer { hosted.window.close() }

        let buttons = accessibilityButtons(in: hosted.host)

        let shortButton = try #require(buttons.first { $0.label == "work:0 1" })
        let longButton = try #require(buttons.first { $0.label == "work:1 \(longTitle)" })
        let fileButton = try #require(buttons.first { $0.label == "File tab: \(longTitle).swift" })
        let dirButton = try #require(buttons.first { $0.label == "File tab: \(directoryState.title)" })
        let browserButton = try #require(buttons.first { $0.label == "Browser tab: \(browserTab.tabLabel)" })
        let simulatorButton = try #require(buttons.first { $0.label == "Simulator tab: \(simulatorTab.tabLabel)" })

        // Short title stays compact; all long titles stay bounded by the 140pt title cap.
        #expect(shortButton.frame.width > 0 && shortButton.frame.width < 55)
        #expect(longButton.frame.width <= TabStripTitleStyle.maxWidth + 45)
        #expect(fileButton.frame.width <= TabStripTitleStyle.maxWidth + 45)
        #expect(dirButton.frame.width <= TabStripTitleStyle.maxWidth + 45)
        #expect(browserButton.frame.width <= TabStripTitleStyle.maxWidth + 45)
        #expect(simulatorButton.frame.width <= TabStripTitleStyle.maxWidth + 45)

        // Hover tooltips expose full untruncated titles (and URL for browser, never placeholder URL for simulator).
        #expect(shortButton.help == "1")
        #expect(longButton.help == longTitle)
        #expect(fileButton.help == "\(longTitle).swift")
        #expect(dirButton.help == directoryState.title)
        #expect(browserButton.help == browserTab.tabStripHelpText)
        #expect(simulatorButton.help == simulatorTab.tabLabel)
        #expect(!(simulatorButton.help?.contains("about:blank") ?? false))

        // Action buttons retain independent tooltips instead of inheriting the title tooltip.
        let returnButton = try #require(buttons.first { $0.label == "Return tab to main window: \(longTitle)" })
        #expect(returnButton.help == "Return to Main Window")
        let closeWindowButton = try #require(buttons.first { $0.label == "Close tab: \(longTitle)" })
        #expect(closeWindowButton.help == "Close tab")
        let moveRightSplitButton = try #require(buttons.first { $0.label == "Move terminal to right: \(longTitle)" })
        #expect(moveRightSplitButton.help == "Move tab to right side")
        let moveLeftSplitButton = try #require(buttons.first { $0.label == "Move browser tab to left: \(browserTab.tabLabel)" })
        #expect(moveLeftSplitButton.help == "Move tab to left side")

        // Directory navigation keeps title, tooltip, AX labels, and AppKit drag label in sync.
        let navigatedPath = "/repo/navigated-target-directory-name-abcdef0123456789"
        fixture.tabs.selectedFileTabId = dirID
        directoryState.navigate(navigatedPath)
        pumpMainRunLoop(hosted.host)

        let updatedButtons = accessibilityButtons(in: hosted.host)
        let navigatedTitle = directoryState.title
        let updatedDirButton = try #require(updatedButtons.first { $0.label == "File tab: \(navigatedTitle)" })
        #expect(updatedDirButton.help == navigatedTitle)
        #expect(updatedDirButton.frame.width <= TabStripTitleStyle.maxWidth + 45)
        let closeDirButton = try #require(updatedButtons.first { $0.label == "Close file tab: \(navigatedTitle)" })
        #expect(closeDirButton.help == "Close tab")
        #expect(updatedButtons.contains { $0.label == "Return tab to main window: \(navigatedTitle)" })

        let dragLabelsAfterNav = dragViews(in: hosted.host).map(\.label)
        #expect(dragLabelsAfterNav.contains(navigatedTitle))

        // Dynamic window rename updates tooltip, AX label, and drag label without unbounded growth.
        let renamedTitle = extraLongTitle
        let renamedWindow = makeLocalWindow(index: 1, name: renamedTitle)
        fixture.tabs.selectedFileTabId = nil
        fixture.windows = [shortWindow, renamedWindow]
        fixture.selectedWindow = renamedWindow
        pumpMainRunLoop(hosted.host)

        let renamedButtons = accessibilityButtons(in: hosted.host)
        let renamedButton = try #require(renamedButtons.first { $0.label == "work:1 \(renamedTitle)" })
        #expect(renamedButton.help == renamedTitle)
        #expect(renamedButton.frame.width <= TabStripTitleStyle.maxWidth + 45)
        #expect(dragViews(in: hosted.host).map(\.label).contains(renamedTitle))
    }

    @Test
    func remoteTabBarConstrainsTitlesPreservesAccessibilityAndTooltips() throws {
        let fixture = Fixture(hostID: "remote-host")
        let shortWindow = makeRemoteWindow(index: 0, name: "1")
        let longWindow = makeRemoteWindow(index: 1, name: longTitle)
        let dirID = UUID()
        let dirTab = FileBrowserTab(id: dirID, path: "/remote/very-long-remote-directory-name-0123456789")
        let browserURL = try #require(URL(string: "https://remote.example.com/dashboard"))
        var browserTab = BrowserTab(url: browserURL, displayTitle: "Remote Dashboard · Very Long Title")
        browserTab.isViewerLocal = true
        var simulatorTab = try BrowserTab(
            url: #require(URL(string: "about:blank")),
            displayTitle: "iPhone 16 Pro · Remote Simulator Long Name"
        )
        simulatorTab.isSimulator = true

        fixture.tabs.openFileTabs = [
            OpenFileTab(
                id: dirID,
                path: "/remote/very-long-remote-directory-name-0123456789",
                directoryPath: "/remote/very-long-remote-directory-name-0123456789",
                isDirectory: true
            ),
        ]
        fixture.tabs.directoryTabs[dirID] = dirTab
        fixture.tabs.openBrowserTabs = [browserTab, simulatorTab]
        fixture.tabs.tabOrder = [.window(shortWindow.stableId), .window(longWindow.stableId), .file(dirID), .browser(browserTab.id), .browser(simulatorTab.id)]
        fixture.tabs.rightSide = [.file(dirID)]
        fixture.tabs.selectedRight = .file(dirID)
        fixture.remoteWindows = [shortWindow, longWindow]
        fixture.selectedRemoteWindow = longWindow

        let hosted = hostInWindow(width: 1_800, height: 48) {
            RemoteBarFixtureView(fixture: fixture)
        }
        defer { hosted.window.close() }

        let buttons = accessibilityButtons(in: hosted.host)

        let shortButton = try #require(buttons.first { $0.label == "work:0 1" })
        let longButton = try #require(buttons.first { $0.label == "work:1 \(longTitle)" })
        let dirButton = try #require(buttons.first { $0.label == dirTab.title })
        let browserButton = try #require(buttons.first { $0.label == "Browser tab: \(browserTab.tabLabel)" })
        let simulatorButton = try #require(buttons.first { $0.label == "Simulator tab: \(simulatorTab.tabLabel)" })

        #expect(shortButton.frame.width > 0 && shortButton.frame.width < 55)
        #expect(longButton.frame.width <= TabStripTitleStyle.maxWidth + 45)
        #expect(dirButton.frame.width <= TabStripTitleStyle.maxWidth + 45)
        #expect(browserButton.frame.width <= TabStripTitleStyle.maxWidth + 45)
        #expect(simulatorButton.frame.width <= TabStripTitleStyle.maxWidth + 45)

        #expect(shortButton.help == "1")
        #expect(longButton.help == longTitle)
        #expect(dirButton.help == dirTab.title)
        #expect(browserButton.help == browserTab.tabStripHelpText)
        #expect(simulatorButton.help == simulatorTab.tabLabel)
        #expect(!(simulatorButton.help?.contains("about:blank") ?? false))

        let closeDirButton = try #require(buttons.first { $0.label == "Close \(dirTab.title)" })
        #expect(closeDirButton.help == "Close tab")
        let moveLeftDirButton = try #require(buttons.first { $0.label == "Move file tab to left: \(dirTab.title)" })
        #expect(moveLeftDirButton.help == "Move tab to left side")

        // Navigating the remote directory updates title, tooltip, and AX label together.
        dirTab.navigate("/remote/another-long-directory-name-9876543210")
        pumpMainRunLoop(hosted.host)

        let updatedButtons = accessibilityButtons(in: hosted.host)
        let updatedDirButton = try #require(updatedButtons.first { $0.label == dirTab.title })
        #expect(updatedDirButton.help == dirTab.title)
        #expect(updatedDirButton.frame.width <= TabStripTitleStyle.maxWidth + 45)
    }

    @Test
    func dragPreviewsCapTabTitlesWithoutAffectingSidebarRooms() throws {
        // SwiftUI TabDragPreview path
        let shortPreview = fittingSize(of: TabDragPreview(label: "1", symbol: .docPlaintextFill))
        let longPreview = fittingSize(of: TabDragPreview(label: longTitle, symbol: .docPlaintextFill))
        let extraLongPreview = fittingSize(of: TabDragPreview(label: extraLongTitle, symbol: .docPlaintextFill))
        let browserLongPreview = fittingSize(of: TabDragPreview(label: extraLongTitle, symbol: .globe))

        #expect(shortPreview.width < 50)
        #expect(longPreview.width <= TabStripTitleStyle.maxWidth + 45)
        #expect(browserLongPreview.width <= TabStripTitleStyle.maxWidth + 45)
        #expect(abs(longPreview.width - extraLongPreview.width) <= 1)

        // AppKit WindowTabDragSource path: workbench tab (truncatesTail: true)
        let shortRect = WindowTabDragSource.dragPreviewTextRect(for: CGSize(width: 24, height: 28), lineHeight: 16)
        #expect(shortRect.width >= 10)
        #expect(shortRect.width <= 24)

        let wideTabSize = CGSize(width: 240, height: 28)
        let wideTabRect = WindowTabDragSource.dragPreviewTextRect(for: wideTabSize, lineHeight: 16)
        #expect(wideTabRect.width == WindowTabDragSource.maxTabPreviewTextWidth)

        let tabImage = WindowTabDragSource.dragPreview(label: extraLongTitle, size: wideTabSize, truncatesTail: true)
        let roomImage = WindowTabDragSource.dragPreview(label: extraLongTitle, size: wideTabSize, truncatesTail: false)

        let tabBitmap = try renderBitmap(tabImage)
        let roomBitmap = try renderBitmap(roomImage)
        let background = try #require(tabBitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))

        // Workbench tab draws inside the 140pt cap and leaves pixels past x = 165 as background.
        let tabRightInk = inkPixelCount(in: tabBitmap, xRange: 165..<232, background: background)
        let tabInsideInk = inkPixelCount(in: tabBitmap, xRange: 10..<145, background: background)
        #expect(tabInsideInk > 20)
        #expect(tabRightInk == 0)

        // Sidebar room drag keeps drawing past 140pt without truncation.
        let roomRightInk = inkPixelCount(in: roomBitmap, xRange: 165..<232, background: background)
        #expect(roomRightInk > 20)
    }

    // MARK: - Fixtures & Helpers

    @Observable
    @MainActor
    final class Fixture {
        let hostID: String?
        let settings: AppSettings
        let coordinator: AppCoordinator
        let manager: MirrorWindowManager
        let suggestions = MarkdownOpenSuggestionStore()
        let tabs = RoomFileTabsState()
        var windows: [LocalTmuxWindow] = []
        var selectedWindow: LocalTmuxWindow?
        var remoteWindows: [TmuxWindow] = []
        var selectedRemoteWindow: TmuxWindow?
        var presented = false

        init(hostID: String? = nil) {
            self.hostID = hostID
            let services = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            } operation: {
                let tmux = TmuxService()
                let settings = AppSettings()
                let coordinator = AppCoordinator(settings: settings)
                let manager = MirrorWindowManager(
                    settings: settings,
                    tmuxService: tmux,
                    paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                    editorSessionManager: EditorSessionManager()
                )
                return (settings, coordinator, manager)
            }
            self.settings = services.0
            self.coordinator = services.1
            self.manager = services.2
        }

        var configuration: NewAgentTabConfiguration {
            .init(
                id: .init(hostID: hostID, sessionName: "work"),
                initialDirectory: "/repo",
                agents: [],
                directorySource: .init(id: "fixture", list: { _ in throw CancellationError() }),
                unavailableReason: nil,
                start: { _ in }
            )
        }

        var tabContext: WorkbenchTabContext {
            WorkbenchTabContext(
                workspaceID: UUID(),
                hostID: hostID,
                sessionName: "work",
                onRejected: { },
                detach: { _, _ in },
                returnToMain: { _ in },
                receive: { _, _, _ in false }
            )
        }
    }

    private struct LocalBarFixtureView: View {
        @Bindable var fixture: Fixture

        var body: some View {
            WindowTabBar(
                session: LocalRoom(sessionName: "work", windows: fixture.windows),
                selectedWindow: fixture.selectedWindow ?? fixture.windows.first,
                isFileBrowserSelected: false,
                isGitBrowserSelected: false,
                gitChangedFileCount: 0,
                isAnyFileViewActive: fixture.tabs.selectedFileTabId != nil,
                sessionTabs: fixture.tabs,
                onSelectWindow: { _ in },
                onCloseWindow: { _ in },
                onNewWindow: { },
                isNewTabMenuPresented: $fixture.presented,
                agentConfiguration: fixture.configuration,
                onRenameWindow: { _ in },
                onSelectFileBrowser: { },
                onSelectGitBrowser: { },
                onCloseGitBrowser: { },
                onSelectFileTab: { _ in },
                onCloseFileTab: { _ in },
                onSelectBrowserTab: { _ in },
                onCloseBrowserTab: { _ in },
                onToggleSplit: { _ in },
                onMoveTab: { _ in },
                onShowInFileExplorer: { _ in },
                onAcceptOpenSuggestion: { _ in },
                onReorderWindows: { _, _ in },
                onReorderFileTabs: { _ in },
                onReorderBrowserTabs: { _ in },
                onNewResource: { _ in }
            )
            .environment(fixture.settings)
            .environment(fixture.coordinator)
            .environment(fixture.manager)
            .environment(fixture.suggestions)
            .environment(\.workbenchTabContext, fixture.tabContext)
        }
    }

    private struct RemoteBarFixtureView: View {
        @Bindable var fixture: Fixture

        var body: some View {
            RemoteWindowTabBar(
                windows: fixture.remoteWindows,
                selectedWindow: fixture.selectedRemoteWindow ?? fixture.remoteWindows.first,
                isHostConnected: true,
                hasCurrentHostState: true,
                openBrowserTabs: fixture.tabs.openBrowserTabs,
                selectedBrowserTabId: fixture.tabs.selectedBrowserTabId,
                sessionTabs: fixture.tabs,
                onSelectWindow: { _ in },
                onCloseWindow: { _ in },
                onNewWindow: { },
                isNewTabMenuPresented: $fixture.presented,
                agentConfiguration: fixture.configuration,
                onRenameWindow: { _ in },
                onSelectBrowserTab: { _ in },
                onCloseBrowserTab: { _ in },
                onToggleSplit: { _ in },
                onReorderWindows: { _, _ in },
                onReorderBrowserTabs: { _ in },
                onSelectFileTab: { _ in },
                onCloseFileTab: { _ in },
                onNewResource: { _ in }
            )
            .environment(fixture.settings)
            .environment(fixture.coordinator)
            .environment(\.workbenchTabContext, fixture.tabContext)
        }
    }

    private struct ButtonAccessibilitySnapshot {
        let label: String
        let help: String?
        let frame: CGRect
    }

    private func makeLocalWindow(index: Int, name: String) -> LocalTmuxWindow {
        LocalTmuxWindow(
            id: "work:\(index)",
            sessionName: "work",
            windowIndex: index,
            windowName: name,
            windowLayout: "",
            isWindowActive: index == 0,
            panes: [
                PaneInfo(
                    paneId: "%\(index + 1)",
                    target: "work:\(index).0",
                    sessionName: "work",
                    windowIndex: index,
                    tmuxWindowId: "@\(index + 1)",
                    paneIndex: 0,
                    command: "zsh",
                    currentPath: "/repo",
                    width: 80,
                    height: 24,
                    isActive: true,
                    paneTitle: name,
                    windowLayout: "",
                    windowName: name,
                    isWindowActive: index == 0
                ),
            ]
        )
    }

    private func makeRemoteWindow(index: Int, name: String) -> TmuxWindow {
        let pane = PaneState(
            paneId: "%\(index + 1)",
            target: "work:\(index).0",
            sessionName: "work",
            windowIndex: index,
            tmuxWindowId: "@\(index + 1)",
            paneIndex: 0,
            command: "zsh",
            currentPath: "/repo",
            width: 80,
            height: 24,
            isActive: true,
            windowLayout: "",
            windowName: name,
            isWindowActive: index == 0
        )
        return TmuxWindow.groupPanes([pane])[0]
    }

    private func fittingSize(of view: some View) -> CGSize {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.fixedSize())
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    private func renderViewPNG(_ view: some View) throws -> Data {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.fixedSize().padding(2).background(Color(nsColor: .windowBackgroundColor)))
        host.frame.size = host.fittingSize
        let window = NSWindow(
            contentRect: host.bounds,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    private func hostInWindow<Content: View>(
        width: CGFloat,
        height: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> (window: NSWindow, host: NSView) {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        let host = NSHostingView(rootView: content().frame(width: width, height: height, alignment: .leading))
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
        window.contentView = host
        window.orderBack(nil)
        pumpMainRunLoop(host)
        return (window, host)
    }

    private func pumpMainRunLoop(_ view: NSView) {
        for _ in 0..<3 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            view.layoutSubtreeIfNeeded()
        }
    }

    private func accessibilityButtons(in root: NSView) -> [ButtonAccessibilitySnapshot] {
        var results: [ButtonAccessibilitySnapshot] = []
        var stack: [Any] = [root]
        var seen = Set<ObjectIdentifier>()

        while let current = stack.popLast() {
            guard let node = current as? NSObject else { continue }
            let id = ObjectIdentifier(node)
            guard seen.insert(id).inserted else { continue }

            let role = accessibilityAttribute("accessibilityRole", from: node) as? String
            if role == NSAccessibility.Role.button.rawValue {
                let rawLabel = (accessibilityAttribute("accessibilityLabel", from: node) as? String)
                    ?? (accessibilityAttribute("accessibilityTitle", from: node) as? String)
                    ?? ""
                let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                let help = accessibilityAttribute("accessibilityHelp", from: node) as? String
                let frame = (node as? NSAccessibilityElementProtocol)?.accessibilityFrame()
                    ?? (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
                    ?? .zero
                if !label.isEmpty {
                    results.append(ButtonAccessibilitySnapshot(label: label, help: help, frame: frame))
                }
            }
            if let children = accessibilityAttribute("accessibilityChildren", from: node) as? [Any] {
                stack.append(contentsOf: children)
            }
            if let view = node as? NSView {
                stack.append(contentsOf: view.subviews)
            }
        }
        return results
    }

    private func accessibilityAttribute(_ selectorName: String, from object: NSObject) -> Any? {
        let selector = Selector(selectorName)
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector)?.takeUnretainedValue()
    }

    private func dragViews(in root: NSView) -> [WindowTabDragSource.DragView] {
        var result: [WindowTabDragSource.DragView] = []
        if let drag = root as? WindowTabDragSource.DragView {
            result.append(drag)
        }
        for subview in root.subviews {
            result.append(contentsOf: dragViews(in: subview))
        }
        return result
    }

    private func renderBitmap(_ image: NSImage) throws -> NSBitmapImageRep {
        let width = Int(ceil(image.size.width))
        let height = Int(ceil(image.size.height))
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: CGRect(origin: .zero, size: image.size))
        return rep
    }

    private func inkPixelCount(in bitmap: NSBitmapImageRep, xRange: Range<Int>, background: NSColor) -> Int {
        var count = 0
        for x in xRange {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let delta = abs(color.redComponent - background.redComponent)
                    + abs(color.greenComponent - background.greenComponent)
                    + abs(color.blueComponent - background.blueComponent)
                if delta > 0.15 {
                    count += 1
                }
            }
        }
        return count
    }
}

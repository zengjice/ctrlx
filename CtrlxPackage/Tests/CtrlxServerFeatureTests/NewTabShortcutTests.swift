@testable import CtrlxCore
import AppKit
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor @Suite(.serialized)
struct NewTabShortcutTests {
    @Test("The active workbench opens its shared picker without sending terminal input", arguments: [nil, "office"] as [String?], [false, true])
    func pickerKeyboard(hostID: String?, detached: Bool) async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        let fixture = Fixture(hostID: hostID, detached: detached)
        let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 400, height: 240), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: FixtureView(fixture: fixture))
        window.makeKeyAndOrderFront(nil)
        defer {
            fixture.presented = false
            window.close()
        }
        try await settle()
        #expect(window.makeFirstResponder(fixture.input))

        try open(window, fixture: fixture)
        let picker = try await popup("new-tab-picker")
        #expect(fixture.resources.isEmpty && fixture.starts == 0)
        try picker.sendEvent(key("\u{1b}", code: 53, window: picker))
        try await settle()
        #expect(!fixture.presented)
        #expect(window.firstResponder === fixture.input)

        try open(window, fixture: fixture)
        let browserPicker = try await popup("new-tab-picker")
        for _ in 0..<3 {
            try browserPicker.sendEvent(key("\u{f701}", code: 125, window: browserPicker))
        }
        try browserPicker.sendEvent(key("\r", code: 36, window: browserPicker))
        try await settle()
        #expect(fixture.resources == [.browser])
        #expect(!fixture.presented && fixture.starts == 0)

        try open(window, fixture: fixture)
        let agentPicker = try await popup("new-tab-picker")
        try agentPicker.sendEvent(key("\r", code: 36, window: agentPicker))
        _ = try await popup("new-agent-tab-panel")
        #expect(fixture.starts == 0)
        fixture.session = "other-room"
        try await settle()
        #expect(!fixture.presented)
        #expect(fixture.input.received.isEmpty)

        fixture.available = false
        try await settle()
        #expect(try !window.performKeyEquivalent(with: key("t", code: 17, modifiers: [.command, .shift], window: window)))
        #expect(!fixture.presented)
    }

    @Test("P2-65: actual tab bars keep New Tab usable after horizontal scrolling", arguments: [nil, "office"] as [String?], [(false, 390.0), (false, 800.0), (true, 390.0), (true, 800.0)])
    func scrolledTabBar(hostID: String?, layout: (split: Bool, width: Double)) async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        let fixture = Fixture(hostID: hostID, detached: false)
        fixture.tabs.openBrowserTabs = (0..<30).map { .init(url: URL(staticString: "about:blank"), displayTitle: "Browser tab \($0)") }
        fixture.tabs.selectedBrowserTabId = fixture.tabs.openBrowserTabs.first?.id
        if layout.split, let last = fixture.tabs.openBrowserTabs.last {
            fixture.tabs.rightSide = [.browser(last.id)]
            fixture.tabs.selectedRight = .browser(last.id)
        }
        let window = NSWindow(contentRect: .init(x: 100, y: 100, width: layout.width, height: 240), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: FixtureView(fixture: fixture, showsTabBar: true))
        window.makeKeyAndOrderFront(nil)
        defer {
            fixture.presented = false
            window.close()
        }
        try await settle()
        let content = try #require(window.contentView)
        let scroll = try #require(scrollViews(in: content).first { ($0.documentView?.bounds.width ?? 0) > $0.contentView.bounds.width + 100 })
        let document = try #require(scroll.documentView)
        scroll.contentView.scroll(to: .init(x: document.bounds.maxX - scroll.contentView.bounds.width, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        #expect(scroll.contentView.bounds.minX > 100)
        let plus = try #require(find("New Tab", in: content, attribute: "accessibilityLabel"))
        let buttonFrame = try frame(of: plus)
        #expect(buttonFrame.width > 0 && buttonFrame.height > 0)
        #expect(window.convertToScreen(content.convert(content.bounds, to: nil)).contains(buttonFrame))
        #expect(window.makeFirstResponder(fixture.input))

        try open(window, fixture: fixture)
        let picker = try await popup("new-tab-picker")
        try picker.sendEvent(key("\u{1b}", code: 53, window: picker))
        try await settle()
        #expect(!fixture.presented && window.firstResponder === fixture.input)

        try click(window.convertFromScreen(buttonFrame), in: window)
        let mousePicker = try await popup("new-tab-picker")
        for _ in 0..<3 {
            try mousePicker.sendEvent(key("\u{f701}", code: 125, window: mousePicker))
        }
        try mousePicker.sendEvent(key("\r", code: 36, window: mousePicker))
        try await settle()
        #expect(fixture.resources == [.browser])
        #expect(!fixture.presented && fixture.starts == 0)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        #expect(!fixture.presented && fixture.input.received.isEmpty)
    }

    @Test("P2-66: native clicks on partially scrolled close buttons never open New Tab", arguments: [nil, "office"] as [String?], [false, true])
    func partiallyScrolledClose(hostID: String?, split: Bool) async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        let fixture = Fixture(hostID: hostID, detached: false)
        fixture.tabs.openBrowserTabs = (0..<30).map { .init(url: URL(staticString: "about:blank"), displayTitle: "Browser tab \($0)") }
        let first = try #require(fixture.tabs.openBrowserTabs.first)
        fixture.tabs.selectedBrowserTabId = first.id
        if split, let last = fixture.tabs.openBrowserTabs.last {
            fixture.tabs.rightSide = [.browser(last.id)]
            fixture.tabs.selectedRight = .browser(last.id)
        }
        let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 564, height: 263), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: FixtureView(fixture: fixture, showsTabBar: true))
        window.makeKeyAndOrderFront(nil)
        defer {
            fixture.presented = false
            window.close()
        }
        try await settle()
        let content = try #require(window.contentView)
        let scroll = try #require(scrollViews(in: content).first { ($0.documentView?.bounds.width ?? 0) > $0.contentView.bounds.width + 100 })
        let viewport = scroll.contentView.convert(scroll.contentView.bounds, to: nil)
        let plus = try #require(find("New Tab", in: content, attribute: "accessibilityLabel"))
        let plusFrame = try window.convertFromScreen(frame(of: plus))
        #expect(plusFrame.maxX <= viewport.minX + 0.5)
        let label = "Close browser tab: Browser tab 0"
        let close = try #require(find(label, in: content, attribute: "accessibilityLabel"))
        let initialFrame = try window.convertFromScreen(frame(of: close))
        let initialOffset = scroll.contentView.bounds.minX
        for inset in [25.25, 37.0, 78.5] {
            scroll.contentView.scroll(to: .init(x: initialOffset + initialFrame.midX - viewport.minX - inset, y: 0))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle()
            let button = try #require(find(label, in: content, attribute: "accessibilityLabel"))
            let buttonFrame = try window.convertFromScreen(frame(of: button))
            #expect(viewport.contains(buttonFrame))
            let previous = fixture.closedBrowserIDs.count
            try click(buttonFrame, in: window)
            try await settle()
            #expect(fixture.closedBrowserIDs.count == previous + 1)
            #expect(fixture.closedBrowserIDs.last == first.id)
            #expect(!fixture.presented)
            fixture.presented = false
            try await settle()
        }
        #expect(fixture.input.received.isEmpty && fixture.starts == 0)
    }

    private func click(_ frame: CGRect, in window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: .init(x: frame.midX, y: frame.midY), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            window.sendEvent(event)
        }
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }

    private func frame(of node: NSObject) throws -> CGRect {
        let selector = NSSelectorFromString("accessibilityFrame")
        let implementation = try #require(node.method(for: selector))
        return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(node, selector)
    }

    private func open(_ window: NSWindow, fixture: Fixture) throws {
        #expect(try window.performKeyEquivalent(with: key("t", code: 17, modifiers: [.command, .shift], window: window)))
        #expect(fixture.presented)
    }

    private func popup(_ identifier: String) async throws -> NSWindow {
        for _ in 0..<100 {
            if let window = NSApp.windows.first(where: { $0.isVisible && contains(identifier, in: $0.contentView) }) {
                try await settle()
                return window
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw MissingPopover(identifier: identifier)
    }

    private func contains(_ identifier: String, in root: Any?) -> Bool {
        find(identifier, in: root) != nil
    }

    private func find(_ value: String, in root: Any?, attribute: String = "accessibilityIdentifier") -> NSObject? {
        guard let node = root as? NSObject else { return nil }
        let selector = NSSelectorFromString(attribute)
        if node.responds(to: selector), node.perform(selector)?.takeUnretainedValue() as? String == value {
            return node
        }
        let children = NSSelectorFromString("accessibilityChildren")
        if node.responds(to: children), let values = node.perform(children)?.takeUnretainedValue() as? [Any] {
            for child in values {
                if let found = find(value, in: child, attribute: attribute) {
                    return found
                }
            }
        }
        return (node as? NSView)?.subviews.lazy.compactMap { find(value, in: $0, attribute: attribute) }.first
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }

    private func key(_ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    private struct MissingPopover: Error { let identifier: String }

    @Observable @MainActor
    final class Fixture {
        let hostID: String?
        let detached: Bool
        var session = "work"
        var presented = false
        var available = true
        var resources: [ResourceTabKind] = []
        var starts = 0
        var closedBrowserIDs: [UUID] = []
        let input = InputView()
        let shortcuts = MacKeyboardShortcuts(preferences: .inMemory())
        let tabs = RoomFileTabsState()
        let settings: AppSettings
        let manager: MirrorWindowManager
        let suggestions = MarkdownOpenSuggestionStore()

        init(hostID: String?, detached: Bool) {
            self.hostID = hostID
            self.detached = detached
            let services = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
            } operation: {
                let tmux = TmuxService()
                let settings = AppSettings()
                let manager = MirrorWindowManager(settings: settings, tmuxService: tmux, paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()), editorSessionManager: EditorSessionManager())
                return (settings, manager)
            }
            self.settings = services.0
            self.manager = services.1
        }

        var configuration: NewAgentTabConfiguration {
            .init(id: .init(hostID: hostID, sessionName: session), initialDirectory: "/repo", agents: [], directorySource: .init(id: "fixture", list: { _ in throw CancellationError() }), unavailableReason: nil, start: { _ in self.starts += 1 })
        }
    }

    private struct FixtureView: View {
        @Bindable var fixture: Fixture
        var showsTabBar = false

        var body: some View {
            VStack {
                if showsTabBar {
                    tabBar
                }
                InputAnchor(input: fixture.input).frame(height: 80)
                if !showsTabBar {
                    NewTabMenuButton(helpText: "New Tab", agentConfiguration: fixture.configuration, isPresented: $fixture.presented, onNewTerminal: { Issue.record("Opening the picker must not create a terminal") }, onNewResource: { fixture.resources.append($0) })
                }
                CommandButton()
            }
            .environment(\.macKeyboardShortcuts, fixture.shortcuts)
            .environment(fixture.settings)
            .environment(fixture.manager)
            .environment(fixture.suggestions)
            .modifier(commands)
        }

        @ViewBuilder private var tabBar: some View {
            if fixture.hostID != nil {
                RemoteWindowTabBar(
                    windows: [], selectedWindow: nil, isHostConnected: true, hasCurrentHostState: true,
                    openBrowserTabs: fixture.tabs.openBrowserTabs, selectedBrowserTabId: fixture.tabs.selectedBrowserTabId, sessionTabs: fixture.tabs,
                    onSelectWindow: { _ in }, onCloseWindow: { _ in }, onNewWindow: { Issue.record("Unexpected terminal creation") }, isNewTabMenuPresented: $fixture.presented, agentConfiguration: fixture.configuration,
                    onRenameWindow: { _ in }, onSelectBrowserTab: { _ in }, onCloseBrowserTab: { fixture.closedBrowserIDs.append($0) }, onToggleSplit: { _ in }, onReorderWindows: { _, _ in }, onReorderBrowserTabs: { _ in },
                    onNewResource: { fixture.resources.append($0) }
                )
            } else {
                WindowTabBar(
                    session: .init(sessionName: fixture.session, windows: []), selectedWindow: nil, isFileBrowserSelected: false, isGitBrowserSelected: false, gitChangedFileCount: 0, isAnyFileViewActive: true, sessionTabs: fixture.tabs,
                    onSelectWindow: { _ in }, onCloseWindow: { _ in }, onNewWindow: { Issue.record("Unexpected terminal creation") }, isNewTabMenuPresented: $fixture.presented, agentConfiguration: fixture.configuration,
                    onRenameWindow: { _ in }, onSelectFileBrowser: { }, onSelectGitBrowser: { }, onCloseGitBrowser: { }, onSelectFileTab: { _ in }, onCloseFileTab: { _ in }, onSelectBrowserTab: { _ in }, onCloseBrowserTab: { fixture.closedBrowserIDs.append($0) }, onToggleSplit: { _ in }, onMoveTab: { _ in }, onShowInFileExplorer: { _ in }, onAcceptOpenSuggestion: { _ in }, onReorderWindows: { _, _ in }, onReorderFileTabs: { _ in }, onReorderBrowserTabs: { _ in },
                    onNewResource: { fixture.resources.append($0) }
                )
            }
        }

        private var commands: MenuCommandsModifier {
            let open: (@MainActor () -> Void)?
            if fixture.available {
                open = { fixture.presented = true }
            } else {
                open = nil
            }
            return MenuCommandsModifier(
                onOpenContentSearch: { }, tabCount: 1, canSelectAdjacentTab: false, onSelectTabAtIndex: { _ in }, onSelectPreviousTab: { }, onSelectNextTab: { }, onSelectPreviousRoom: { }, onSelectNextRoom: { }, onNewLocalRoom: { },
                onNewTab: open,
                onNewTerminal: nil, onFork: nil, onSwitchRoom: nil, onToggleVoiceInput: nil, allowsRoomNavigation: !fixture.detached
            )
        }
    }

    private struct CommandButton: View {
        @FocusedValue(\.workbenchMenuActions) private var actions
        var body: some View {
            Button("New Tab…") { actions?.newTab?() }
                .macKeyboardShortcut(.newTab)
                .disabled(actions?.newTab == nil)
        }
    }

    final class InputView: NSView {
        var received: [String] = []
        override var acceptsFirstResponder: Bool {
            true
        }

        override func keyDown(with event: NSEvent) {
            received.append(event.characters ?? "")
        }
    }

    private struct InputAnchor: NSViewRepresentable {
        let input: InputView
        func makeNSView(context: Context) -> InputView {
            input
        }

        func updateNSView(_ view: InputView, context: Context) { }
    }
}

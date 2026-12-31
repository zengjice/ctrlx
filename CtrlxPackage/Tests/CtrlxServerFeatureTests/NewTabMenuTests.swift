#if os(macOS)
    @testable import CtrlxCore
    import AppKit
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerFeature

    @MainActor
    @Suite(.serialized)
    struct NewTabMenuTests {
        private var configuration: NewAgentTabConfiguration {
            .init(
                id: .init(hostID: nil, sessionName: "work"), initialDirectory: "/repo", agents: [],
                directorySource: .init(id: "host", list: { _ in throw CancellationError() }),
                unavailableReason: nil, start: { _ in Issue.record("Opening the picker must not launch an Agent") }
            )
        }

        @Test("The shared picker starts with Agent and preserves Terminal, resource and Git actions")
        func localActions() {
            var presented = true
            var terminalCount = 0
            var resources: [ResourceTabKind] = []
            var gitCount = 0
            let menu = NewTabMenuButton(
                helpText: "New Tab", agentConfiguration: configuration,
                isPresented: .init(get: { presented }, set: { presented = $0 }),
                onNewTerminal: { terminalCount += 1 }, onOpenGit: { gitCount += 1 },
                onNewResource: { resources.append($0) }
            )
            let items = menu.items
            #expect(items.map(\.id) == [.agent, .terminal, .resource(.files), .resource(.browser), .resource(.simulator), .git])
            #expect(terminalCount == 0)
            #expect(resources.isEmpty)
            #expect(gitCount == 0)
            for item in items.dropFirst() {
                item.action()
            }
            #expect(!presented)
            #expect(terminalCount == 1)
            #expect(resources == [.files, .browser, .simulator])
            #expect(gitCount == 1)
        }

        @Test("Disconnected Viewer disables Terminal and does not invent unavailable actions")
        func disconnectedActions() {
            let menu = NewTabMenuButton(
                helpText: "New Tab", agentConfiguration: configuration, isPresented: .constant(true),
                isTerminalDisabled: true, onNewTerminal: { Issue.record("Unavailable Terminal action") }
            )
            #expect(menu.items.map(\.id) == [.agent, .terminal])
            #expect(menu.items.first?.isEnabled == true)
            #expect(menu.items.last?.isEnabled == false)
        }

        @Test("The toolbar and tab picker reuse creation actions without triggering them while opening")
        func sharedCreationActions() {
            var invoked: [NewTabMenuItem.ID] = []
            let items = NewTabMenuItem.creationItems(
                onNewAgent: { invoked.append(.agent) },
                onNewTerminal: { invoked.append(.terminal) },
                onNewResource: { invoked.append(.resource($0)) },
                onOpenGit: { invoked.append(.git) }
            )
            #expect(items.map(\.title) == ["New Agent…", "New Terminal", "New Files", "New Browser", "New iOS Simulator", "Open Git"])
            #expect(invoked.isEmpty)
            for item in items {
                item.action()
            }
            #expect(invoked == items.map(\.id))
            let remote = NewTabMenuItem.creationItems(onNewAgent: { }, onNewTerminal: { }, onNewResource: { _ in })
            #expect(remote.map(\.id) == Array(items.dropLast()).map(\.id))
        }

        @Test("The tab toolbar exposes notes/resource actions in main workbench and tab lifecycle actions when enabled", arguments: [true, false])
        func toolbarActions(connected: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            var closes = 0
            var selected: [TabDragPayload] = []
            var notes: [Bool] = []
            var archivedOpens = 0
            let file = UUID(), browser = UUID()
            let view = WorkbenchTabToolbar(
                files: [.init(id: file, path: "/repo")], browsers: [.init(id: browser, url: URL(staticString: "about:blank"))],
                creationItems: NewTabMenuItem.creationItems(onNewAgent: { }, onNewTerminal: { }),
                fork: .init(sources: [], unavailableReason: nil, open: { }),
                isConnected: connected, showsTerminal: false,
                notesBadge: RoomNotesBadge(activeCount: 3, hasDueReminder: true),
                showNotes: { notes.append($0) },
                archivedAgentsCount: 10,
                showArchivedAgents: { archivedOpens += 1 },
                showsTabLifecycleActions: true,
                select: { selected.append($0) }, fit: { }, close: { closes += 1 }
            )
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: 0, width: 800, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            window.orderBack(nil)
            window.contentView?.layoutSubtreeIfNeeded()
            defer { window.close() }
            for id in ["agent-notes-open", "agent-notes-new", "archived-agents-open", "workbench-new-tab", "workbench-open-files", "workbench-open-browser", "workbench-open-simulator"] {
                _ = try await element(id, in: window)
            }
            func press(_ button: NSObject) throws {
                let selector = NSSelectorFromString("accessibilityPerformPress")
                let implementation = try #require(button.method(for: selector))
                _ = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(button, selector)
            }
            try press(await element("workbench-open-files", in: window))
            try press(await element("workbench-open-browser", in: window))
            let notesButton = try await element("agent-notes-open", in: window)
            #expect(notesButton.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "3 active notes, reminder due")
            try press(notesButton)
            try press(await element("agent-notes-new", in: window))
            let archivedButton = try await element("archived-agents-open", in: window)
            #expect(archivedButton.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == "10 archived agents")
            try press(archivedButton)
            #expect(notes == (connected ? [false, true] : []))
            #expect(archivedOpens == (connected ? 1 : 0))
            let expected: [TabDragPayload] = connected ? [.file(file), .browser(browser)] : []
            #expect(selected == expected)
            let close = try await element("workbench-close-tab", in: window)
            try press(close)
            #expect(closes == (connected ? 1 : 0))
        }

        @Test("Main workbench toolbar omits duplicate tab create and close buttons while keeping New Note and resource menus")
        func mainWorkbenchToolbarDeduplicatesTabLifecycleControls() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let view = WorkbenchTabToolbar(
                files: [], browsers: [],
                creationItems: NewTabMenuItem.creationItems(onNewAgent: { }, onNewTerminal: { }),
                fork: .init(sources: [], unavailableReason: nil, open: { }),
                isConnected: true, showsTerminal: true,
                showNotes: { _ in },
                showArchivedAgents: { },
                select: { _ in }, fit: { }, close: { }
            )
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: 0, width: 800, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            window.orderBack(nil)
            window.contentView?.layoutSubtreeIfNeeded()
            defer { window.close() }
            for id in ["agent-notes-open", "agent-notes-new", "archived-agents-open", "workbench-open-files", "workbench-open-browser", "workbench-open-simulator"] {
                _ = try await element(id, in: window)
            }
            #expect(find("workbench-new-tab", in: window.contentView) == nil)
            #expect(find("workbench-close-tab", in: window.contentView) == nil)
        }

        @Test(
            "Toolbar numeric and reminder badges stay inside the macOS toolbar pill bounds without shifting icons",
            arguments: [
                (RoomNotesBadge(activeCount: 4, hasDueReminder: false), 10 as Int?),
                (RoomNotesBadge(activeCount: 150, hasDueReminder: true), 150 as Int?),
                (RoomNotesBadge(activeCount: 0, hasDueReminder: true), nil as Int?),
                (nil as RoomNotesBadge?, nil as Int?),
            ]
        )
        func toolbarBadgesStayWithinToolbarItemBounds(notesBadge: RoomNotesBadge?, archivedCount: Int?) async throws {
            _ = NSApplication.shared
            struct ToolbarHost: View {
                let notesBadge: RoomNotesBadge?
                let archivedCount: Int?

                var body: some View {
                    Color.clear
                        .frame(width: 960, height: 140)
                        .toolbar(removing: .title)
                        .toolbar {
                            ToolbarItemGroup(placement: .primaryAction) {
                                WorkbenchTabToolbar(
                                    files: [],
                                    browsers: [],
                                    creationItems: NewTabMenuItem.creationItems(onNewAgent: { }, onNewTerminal: { }),
                                    fork: .init(sources: [], unavailableReason: nil, open: { }),
                                    isConnected: true,
                                    showsTerminal: true,
                                    notesBadge: notesBadge,
                                    showNotes: { _ in },
                                    archivedAgentsCount: archivedCount,
                                    showArchivedAgents: { },
                                    select: { _ in },
                                    fit: { },
                                    close: { }
                                )
                            }
                        }
                }
            }

            let hosting = NSHostingController(rootView: ToolbarHost(notesBadge: notesBadge, archivedCount: archivedCount))
            let window = NSWindow(contentViewController: hosting)
            window.isReleasedWhenClosed = false
            window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
            window.setFrame(CGRect(x: -10_000, y: 0, width: 960, height: 180), display: true)
            window.toolbarStyle = .unified
            window.orderBack(nil)
            defer { window.close() }

            var toolbarView: NSView?
            for _ in 0..<100 {
                window.layoutIfNeeded()
                if let candidate = window.toolbar?.items.compactMap(\.view).first(where: { $0.bounds.width > 120 && $0.bounds.height > 0 }) {
                    toolbarView = candidate
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            let itemView = try #require(toolbarView)
            try await Task.sleep(for: .milliseconds(60))
            window.layoutIfNeeded()

            let itemLayer = try #require(itemView.layer)
            let containerBounds = itemLayer.bounds
            let sublayers = itemLayer.sublayers ?? []
            #expect(!sublayers.isEmpty)

            let expectedBadgeCount = (notesBadge?.isVisible == true ? 1 : 0) + ((archivedCount ?? 0) > 0 ? 1 : 0)
            let badgeLayers = sublayers.filter { $0.cornerRadius >= 3 && $0.frame.width > 0 && $0.frame.height > 0 }
            #expect(badgeLayers.count == expectedBadgeCount, "Expected \(expectedBadgeCount) rendered badge layer(s), found \(badgeLayers.count)")

            // Every rendered badge/text/icon layer must stay inside the toolbar item bounds
            // so macOS Liquid Glass (`NSGlassEffectView`) never clips the top or trailing edge.
            for layer in sublayers {
                guard layer.frame.width > 0, layer.frame.height > 0 else { continue }
                #expect(
                    layer.frame.minY >= containerBounds.minY - 0.5 && layer.frame.maxY <= containerBounds.maxY + 0.5,
                    "Toolbar sublayer \(type(of: layer)) frame \(layer.frame) overflows vertical bounds \(containerBounds)"
                )
                #expect(
                    layer.frame.minX >= containerBounds.minX - 0.5 && layer.frame.maxX <= containerBounds.maxX + 0.5,
                    "Toolbar sublayer \(type(of: layer)) frame \(layer.frame) overflows horizontal bounds \(containerBounds)"
                )
            }

            // Each badge must stay horizontally inside its own button's backing frame so it
            // never encroaches on adjacent toolbar buttons (especially for "10" / "99+").
            let buttonFrames = sublayers
                .filter { String(describing: type(of: $0)).contains("NSViewBackingLayer") && $0.frame.width > 0 && $0.frame.height >= 28 }
                .map(\.frame)
            for badge in badgeLayers {
                let containedInOwnButton = buttonFrames.contains { buttonFrame in
                    badge.frame.minX >= buttonFrame.minX - 0.5 && badge.frame.maxX <= buttonFrame.maxX + 0.5
                }
                #expect(containedInOwnButton, "Badge layer frame \(badge.frame) overflows its own toolbar button frame \(buttonFrames)")
            }

            // Badged icons must remain vertically aligned with neighboring unbadged toolbar icons.
            let symbolYs = sublayers
                .filter { String(describing: type(of: $0)).contains("ImageLayer") && $0.frame.height >= 12 }
                .map(\.frame.minY)
            #expect(symbolYs.count >= 5)
            if let minY = symbolYs.min(), let maxY = symbolYs.max() {
                #expect(maxY - minY <= 2.5, "Toolbar icon vertical alignment drifted across icons: \(symbolYs)")
            }
        }

        @Test("Return opens Agent by default; arrows select other enabled entries", arguments: [0, 1, 2])
        func keyboardSelection(mode: Int) async throws {
            _ = NSApplication.shared
            var chosen: NewTabMenuItem.ID?
            let items: [NewTabMenuItem] = [
                .init(id: .agent, title: "New Agent…", image: Symbols.sparkles.image) { chosen = .agent },
                .init(id: .terminal, title: "New Terminal", image: Symbols.terminal.image, isEnabled: mode != 2) { chosen = .terminal },
                .init(id: .resource(.browser), title: "New Browser", image: Symbols.globe.image) { chosen = .resource(.browser) },
            ]
            let window = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 230, height: 150),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: NewTabPicker(items: items))
            window.orderBack(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(150))
            if mode != 0 {
                try window.sendEvent(key(code: 125, characters: "\u{f701}", window: window))
                try await Task.sleep(for: .milliseconds(50))
            }
            try window.sendEvent(key(code: 36, characters: "\r", window: window))
            try await Task.sleep(for: .milliseconds(50))
            #expect(chosen == (mode == 0 ? .agent : mode == 1 ? .terminal : .resource(.browser)))
        }

        @Test("New Agent shows two vertical cards and scrolls additional Agent types", arguments: [false, true])
        func agentPanelInitialLayout(hasAdditionalAgent: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let agents: [RoomLaunchAgent] = [
                .init(id: "codex", name: "Codex", providers: [.init(id: "openai", name: "OpenAI (official login)")]),
                .init(id: "claude-code", name: "Claude Code", providers: [.init(id: "anthropic", name: "Anthropic (official login)")]),
            ]
            let config = NewAgentTabConfiguration(
                id: .init(hostID: nil, sessionName: "work"), initialDirectory: "/Host/Projects/work",
                agents: agents + (hasAdditionalAgent ? [.init(id: "future", name: "Future Agent")] : []),
                directorySource: .init(id: "host", list: { _ in
                    Issue.record("Opening the panel must not browse directories")
                    throw CancellationError()
                }),
                unavailableReason: nil, start: { _ in Issue.record("Opening the panel must not launch an Agent") }
            )
            let hosting = NSHostingView(rootView: NewAgentTabPanel(configuration: config))
            let window = NSWindow(contentRect: .init(origin: .init(x: -10_000, y: -10_000), size: hosting.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(200))
            hosting.layoutSubtreeIfNeeded()
            let scroll = try #require(scrollView(in: hosting))
            let visible = window.convertToScreen(scroll.contentView.convert(scroll.contentView.bounds, to: nil))
            var titleFrames: [CGRect] = []
            for agent in agents {
                for identifier in [agent.name, "\(agent.name) directory on Host", "Start \(agent.name)"] {
                    let control = try await element(identifier, in: window)
                    let frame = try frame(of: control)
                    #expect(frame.width > 0 && frame.height > 0 && visible.contains(frame), "\(identifier) must be fully visible: \(frame) inside \(visible)")
                    if identifier == agent.name {
                        titleFrames.append(frame)
                    }
                }
            }
            #expect(titleFrames[0].minY > titleFrames[1].maxY)
            #expect(abs(titleFrames[0].minX - titleFrames[1].minX) < 1)
            let document = try #require(scroll.documentView)
            if hasAdditionalAgent {
                #expect(document.bounds.height > scroll.contentView.bounds.height)
                let y = document.isFlipped ? document.bounds.maxY - scroll.contentView.bounds.height : document.bounds.minY
                scroll.contentView.scroll(to: .init(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                try await Task.sleep(for: .milliseconds(100))
                let start = try await element("Start Future Agent", in: window)
                #expect(try visible.contains(frame(of: start)))
            } else {
                #expect(document.bounds.height <= scroll.contentView.bounds.height)
            }
        }

        private func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView {
                return scroll
            }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }

        private func frame(of node: NSObject) throws -> CGRect {
            let selector = NSSelectorFromString("accessibilityFrame")
            let implementation = try #require(node.method(for: selector))
            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(node, selector)
        }

        private func element(_ identifier: String, in window: NSWindow) async throws -> NSObject {
            for _ in 0..<100 {
                if let node = find(identifier, in: window.contentView) {
                    return node
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw MissingElement(identifier: identifier)
        }

        private struct MissingElement: Error { let identifier: String }

        private func find(_ identifier: String, in root: Any?) -> NSObject? {
            guard let node = root as? NSObject else { return nil }
            for name in ["accessibilityIdentifier", "accessibilityLabel", "accessibilityValue"] {
                let selector = NSSelectorFromString(name)
                if node.responds(to: selector), node.perform(selector)?.takeUnretainedValue() as? String == identifier {
                    return node
                }
            }
            let childrenSelector = NSSelectorFromString("accessibilityChildren")
            if node.responds(to: childrenSelector) {
                for child in node.perform(childrenSelector)?.takeUnretainedValue() as? [Any] ?? [] {
                    if let match = find(identifier, in: child) {
                        return match
                    }
                }
            }
            for child in (node as? NSView)?.subviews ?? [] {
                if let match = find(identifier, in: child) {
                    return match
                }
            }
            return nil
        }

        private func key(code: UInt16, characters: String, window: NSWindow) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
            ))
        }
    }
#endif

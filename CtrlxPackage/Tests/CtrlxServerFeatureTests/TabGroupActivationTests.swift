@testable import CtrlxCore
import AppKit
import ConcurrencyExtras
import CtrlxCommon
import CtrlxNetworking
import Observation
import SwiftUI
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct TabGroupActivationTests {
    @Test("Group titles show member attention, prefer questions and ignore other tabs", arguments: [false, true])
    func groupAttention(rightSide: Bool) async throws {
        try await withMainSerialExecutor {
            let fixture = Fixture(rightSide: rightSide, history: 1, terminalGroup: true)
            func pane(_ id: String, window: String, state: AgentState) -> PaneState {
                .init(paneId: id, sessionName: "work", tmuxWindowId: window, agentSession: .init(paneId: id, state: state))
            }
            let question = AgentState.awaitingReplies(.init(questions: []), requestID: "question")
            let outside = pane("%3", window: "@outside", state: question)
            fixture.state.panes = [pane("%1", window: "@1", state: .idle), pane("%2", window: "@2", state: .doneWorking(summary: "Done")), outside]
            let window = host(fixture)
            defer { window.contentView = nil
                window.close()
            }
            _ = try await waitFor("tab-group-header", value: AgentAttention.other.accessibilityLabel, in: window)
            fixture.state.panes[0] = pane("%1", window: "@1", state: question)
            _ = try await waitFor("tab-group-header", value: AgentAttention.question.accessibilityLabel, in: window)
            fixture.state.panes = [pane("%1", window: "@1", state: .idle), pane("%2", window: "@2", state: .idle), outside]
            _ = try await waitFor("tab-group-header", value: "", in: window)
        }
    }

    @Test("A group click activates the title member without expanding its list", arguments: [false, true], [0, 1, 2, 3])
    func activateTitleMember(rightSide: Bool, history: Int) async throws {
        try await withMainSerialExecutor {
            let fixture = Fixture(rightSide: rightSide, history: history)
            let window = host(fixture)
            defer { window.contentView = nil
                window.close()
            }
            let header = try await waitFor("tab-group-header", in: window)
            let expected = history == 1 ? fixture.members[1] : fixture.members[0]
            #expect(press(header))
            await Task.megaYield()
            #expect(fixture.state.selection == expected)
            #expect(fixture.state.activated == [expected])
            #expect(element(fixture.memberIdentifier(0), in: window.contentView) == nil)
            #expect(fixture.tabs.lastSelectedGroupTabs[rightSide]?[fixture.group] == expected)
        }
    }

    @Test("Title clicks only select; a single arrow click shows tabs without changing selection", arguments: [false, true], [false, true])
    func nativeDisclosureClick(manual: Bool, rightSide: Bool) async throws {
        try await withMainSerialExecutor {
            let fixture = Fixture(rightSide: rightSide, history: 1, manual: manual)
            let window = host(fixture)
            defer { window.contentView = nil
                window.close()
            }
            NSApp.setActivationPolicy(.accessory)
            window.setFrameOrigin(.init(x: 100, y: 100))
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            _ = try await waitFor("tab-group-header", in: window)
            try await click("tab-group-header", in: window, count: 1)
            #expect(fixture.state.selection == fixture.members[1])
            #expect(!NSApp.windows.contains { element(fixture.memberIdentifier(0), in: $0.contentView) != nil })
            try await click("tab-group-header", in: window, count: 2)
            #expect(fixture.state.selection == fixture.members[1])
            #expect(!NSApp.windows.contains { element(fixture.memberIdentifier(0), in: $0.contentView) != nil })
            fixture.state.selection = .window("@outside")
            await Task.megaYield()
            let activated = fixture.state.activated
            try await click("tab-group-disclosure", in: window, count: 1)
            #expect(fixture.state.selection == .window("@outside"))
            #expect(fixture.state.activated == activated)
            #expect(fixture.tabs.lastSelectedGroupTabs[rightSide]?[fixture.group] == fixture.members[1])
            var row: NSObject?
            for _ in 0..<80 {
                row = NSApp.windows.lazy.compactMap { element(fixture.memberIdentifier(0), in: $0.contentView) }.first
                if row != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            let first = try #require(row)
            #expect(press(first))
            await Task.megaYield()
            #expect(fixture.state.selection == fixture.members[0])
        }
    }

    private func host(_ fixture: Fixture) -> NSWindow {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Probe(fixture: fixture))
        window.orderBack(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func click(_ id: String, in window: NSWindow, count: Int) async throws {
        let header = try await waitFor(id, in: window)
        let selector = NSSelectorFromString("accessibilityFrame")
        let implementation = try #require(header.method(for: selector))
        let frame = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(header, selector)
        let point = window.convertPoint(fromScreen: .init(x: frame.midX, y: frame.midY))
        let time = ProcessInfo.processInfo.systemUptime
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: time, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1))
        }
        try window.sendEvent(event(.leftMouseDown))
        try window.sendEvent(event(.leftMouseUp))
        try await Task.sleep(for: .milliseconds(60))
    }

    private func waitFor(_ id: String, value: String? = nil, in window: NSWindow) async throws -> NSObject {
        for _ in 0..<100 {
            if
                let found = element(id, in: window.contentView),
                value == nil || found.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String == value {
                return found
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw MissingElement(id: id)
    }

    private func element(_ id: String, in root: Any?) -> NSObject? {
        guard let object = root as? NSObject else { return nil }
        let selector = NSSelectorFromString("accessibilityIdentifier")
        if object.responds(to: selector), object.perform(selector)?.takeUnretainedValue() as? String == id {
            return object
        }
        let children = NSSelectorFromString("accessibilityChildren")
        if object.responds(to: children) {
            for child in object.perform(children)?.takeUnretainedValue() as? [Any] ?? [] {
                if let found = element(id, in: child) {
                    return found
                }
            }
        }
        for child in (object as? NSView)?.subviews ?? [] {
            if let found = element(id, in: child) {
                return found
            }
        }
        return nil
    }

    private func press(_ object: NSObject) -> Bool {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard object.responds(to: selector), let implementation = object.method(for: selector) else { return false }
        return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
    }

    private struct MissingElement: Error { let id: String }

    @MainActor
    private struct Fixture {
        let rightSide: Bool
        let probeID = UUID()
        let tabs = RoomFileTabsState()
        let state = TabGroupProbeState()
        let members: [TabDragPayload]
        let group: RoomTabGroup

        func memberIdentifier(_ index: Int) -> String {
            "group-member-\(probeID)-\(index)"
        }

        init(rightSide: Bool, history: Int, manual: Bool = true, terminalGroup: Bool = false) {
            self.rightSide = rightSide
            let first = FileBrowserTab(path: "/first", sourcePaneID: "%1")
            let second = FileBrowserTab(path: "/second", sourcePaneID: "%1")
            self.members = terminalGroup ? [.window("@1"), .window("@2")] : [.file(first.id), .file(second.id)]
            self.group = manual ? .manual(UUID()) : .resource(.files)
            tabs.directoryTabs = [first.id: first, second.id: second]
            if case let .manual(id) = group {
                tabs.manualTabGroups = [members[0]: id, members[1]: id]
            }
            state.selection = history == 2 ? members[0] : .window("@outside")
            if history == 1 || history == 2 {
                tabs.lastSelectedGroupTabs[rightSide] = [group: members[1]]
            }
            if history == 3 {
                tabs.lastSelectedGroupTabs[rightSide] = [group: .file(UUID())]
            }
        }
    }

    private struct Probe: View {
        let fixture: Fixture

        var body: some View {
            HStack {
                PaneLinkedTabStrip(
                    order: fixture.members, sessionOrder: fixture.members, tabs: fixture.tabs, panes: fixture.state.panes, paneOrder: ["%1"],
                    selection: fixture.state.selection, rightSide: fixture.rightSide,
                    title: { $0 == fixture.members[0] ? "First" : "Second" },
                    onSelect: { fixture.state.activate($0) }, onDrop: { _, _ in false }, onEndDrop: { _, _ in false },
                    onUngroup: { _ in }, onGroupMoved: { _ in }, trailingDropID: "group-test-trailing"
                ) { tab in
                    Button(tab == fixture.members[0] ? "First" : "Second") { fixture.state.activate(tab) }
                        .accessibilityIdentifier(fixture.memberIdentifier(tab == fixture.members[0] ? 0 : 1))
                } accessory: { EmptyView() }
            }
        }
    }
}

@MainActor
@Observable
final private class TabGroupProbeState {
    var selection: TabDragPayload?
    var panes: [PaneState] = []
    var activated: [TabDragPayload] = []
    func activate(_ tab: TabDragPayload) {
        selection = tab
        activated.append(tab)
    }
}

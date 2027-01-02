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

struct RoomSwitcherTests {
    @Test("Search matches display titles and hosts without merging same-named sessions")
    func search() {
        let local = RoomSwitcherItem(id: .local(sessionName: "work"), name: "work", title: "Local project", host: "This Mac")
        let remote = RoomSwitcherItem(id: .remote(hostID: "office", sessionName: "work"), name: "work", title: "服务器开发", host: "Office")
        #expect(RoomSwitcherItem.matching([local, remote], query: " work ").map(\.id) == [local.id, remote.id])
        #expect(RoomSwitcherItem.matching([local, remote], query: "OFFICE 开发").map(\.id) == [remote.id])
        #expect(RoomSwitcherItem.matching([local, remote], query: "missing").isEmpty)
        #expect(RoomSwitcherItem.matching([remote, local], query: "  ") == [remote, local])
    }

    @Test("WorkspaceRoom switcher items preserve emoji and color metadata for icon rendering")
    func workspaceRoomMetadata() throws {
        let roomID = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555551"))
        let defaultItem = RoomSwitcherItem(
            id: .workspaceRoom(id: roomID),
            name: "Alpha",
            title: "Alpha",
            host: "Room",
            emoji: nil,
            color: RoomColor.green.rawValue
        )
        let emojiItem = RoomSwitcherItem(
            id: .workspaceRoom(id: roomID),
            name: "Beta",
            title: "Beta",
            host: "Room",
            emoji: "🚀",
            color: RoomColor.blue.rawValue
        )

        #expect(defaultItem.emoji == nil)
        #expect(defaultItem.color == "green")
        #expect(emojiItem.emoji == "🚀")
        #expect(emojiItem.color == "blue")
        #expect(RoomSwitcherItem.matching([defaultItem, emojiItem], query: "alpha") == [defaultItem])
    }

    @MainActor
    @Test("RoomSwitcherView renders identicons for default WorkspaceRooms, emoji for custom rooms, and leaves Folders unchanged")
    func switcherRendersWorkspaceRoomIconsOnly() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        let identiconRoomID = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555551"))
        let emojiRoomID = try #require(UUID(uuidString: "22222222-3333-4444-5555-666666666662"))
        let items: [RoomSwitcherItem] = [
            RoomSwitcherItem(
                id: .workspaceRoom(id: identiconRoomID),
                name: "Alpha",
                title: "Alpha",
                host: "Room",
                emoji: nil,
                color: RoomColor.purple.rawValue
            ),
            RoomSwitcherItem(
                id: .workspaceRoom(id: emojiRoomID),
                name: "Rocket",
                title: "Rocket",
                host: "Room",
                emoji: "🚀",
                color: nil
            ),
            RoomSwitcherItem(
                id: .local(sessionName: "folder-a"),
                name: "folder-a",
                title: "Folder A",
                host: "This Mac"
            ),
        ]

        let view = RoomSwitcherView(items: items, current: nil, onSelect: { _ in })
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 480, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        NSApp.setActivationPolicy(.accessory)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let alphaID = "session-switcher-result-room-\(identiconRoomID.uuidString)"
        let rocketID = "session-switcher-result-room-\(emojiRoomID.uuidString)"
        let folderID = "session-switcher-result-local-folder-a"

        var labelsByID: [String: String] = [:]
        for _ in 0..<60 {
            host.layoutSubtreeIfNeeded()
            var queue: [Any] = [host]
            var visited: Set<ObjectIdentifier> = []
            while !queue.isEmpty {
                guard let node = queue.removeFirst() as? NSObject, visited.insert(ObjectIdentifier(node)).inserted else { continue }
                if let id = switcherAttribute("accessibilityIdentifier", from: node) as? String, !id.isEmpty {
                    let combinedLabel = [
                        switcherAttribute("accessibilityLabel", from: node) as? String,
                        switcherAttribute("accessibilityTitle", from: node) as? String,
                        switcherAttribute("accessibilityValue", from: node) as? String,
                    ].compactMap { $0 }.joined(separator: " ")
                    if !combinedLabel.isEmpty || labelsByID[id] == nil {
                        labelsByID[id] = combinedLabel
                    }
                }
                queue += switcherAttribute("accessibilityChildren", from: node) as? [Any] ?? []
                if let nsView = node as? NSView {
                    queue += nsView.subviews
                }
            }
            if labelsByID[alphaID] != nil, labelsByID[rocketID] != nil, labelsByID[folderID] != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        let alphaLabel = try #require(labelsByID[alphaID])
        let rocketLabel = try #require(labelsByID[rocketID])
        let folderLabel = try #require(labelsByID[folderID])

        // Default WorkspaceRoom renders WorkspaceRoomIconView ("Room icon"), custom emoji room renders RoomEmojiBadge ("emoji 🚀"),
        // and local Folder retains its Folder/RoomStatus icon without WorkspaceRoom identicon or emoji badge.
        #expect(alphaLabel.contains("Room icon"))
        #expect(!alphaLabel.contains("emoji"))
        #expect(rocketLabel.contains("emoji 🚀"))
        #expect(!rocketLabel.contains("Room icon"))
        #expect(!folderLabel.contains("Room icon"))
        #expect(!folderLabel.contains("emoji"))
    }

    @MainActor
    private func switcherAttribute(_ name: String, from node: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue()
    }
}

@MainActor
@Suite(.serialized)
struct WorkbenchSplitFocusTests {
    @Test("Native clicks only select a split in their own visible workbench")
    func clickRouting() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = WorkbenchSplitFocusView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let tabs = RoomFileTabsState()
        tabs.rightSide = [.window("@2")]
        tabs.splitRatio = 0.85
        view.tabs = tabs
        let store = WorkbenchTabStore()
        view.onInteraction = { store.userDidSelectTab(hostID: "pair", session: "project") }
        window.contentView = view
        defer { view.stop()
            window.close()
        }

        func click(_ x: CGFloat, number: Int) throws {
            let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: x, y: 100), modifierFlags: [], timestamp: 0, windowNumber: number, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            view.record(event)
        }
        try click(850, number: window.windowNumber)
        #expect(tabs.isRightPaneFocused)
        try click(20, number: 0)
        #expect(tabs.isRightPaneFocused)
        #expect(store.tabSelectionRevision(hostID: "pair", session: "project") == 1)
        try click(200, number: window.windowNumber)
        #expect(!tabs.isRightPaneFocused)
        view.isHidden = true
        try click(850, number: window.windowNumber)
        #expect(!tabs.isRightPaneFocused)
        #expect(store.tabSelectionRevision(hostID: "pair", session: "project") == 2)
        view.isHidden = false
        tabs.rightSide = []
        try click(850, number: window.windowNumber)
        #expect(!tabs.isRightPaneFocused)
        #expect(store.tabSelectionRevision(hostID: "pair", session: "project") == 3)
        #expect(view.hitTest(NSPoint(x: 30, y: 30)) == nil)
    }
}

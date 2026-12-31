@testable import CtrlxCore
import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor @Suite("Independent resource sessions")
struct IndependentResourceTests {
    @Test("A last-tab move retains notes and independent resources across restoration, but drops empty rooms", arguments: ["notes", "files", "empty"])
    func agentTabMoveRetainsRoom(_ content: String) throws {
        let store = HostResourceRoomStore(), source = UUID(), target = UUID()
        let notes: Set<UUID> = content == "notes" ? [source] : []
        let files: Set<UUID> = content == "files" ? [source] : []
        let before = pane(session: source, name: "source")
        let after = pane(session: target, name: "target", moving: before.workspaceIdentity)
        store.update([before])
        let original = try store.reserve(source)
        store.update([after])
        store.retainResources(in: files, roomsWithNotes: notes)
        store.update([after])
        store.retainResources(in: files, roomsWithNotes: notes)
        store.release(source)
        #expect(store.sessions.contains(original) == (content != "empty"))
        let restored = HostResourceRoomStore()
        restored.restore(store.sessions)
        restored.retainResources(in: files, roomsWithNotes: notes)
        restored.update([pane(session: target, name: "target")])
        #expect(restored.sessions.contains(original) == (content != "empty"))
        restored.retainResources(in: [])
        #expect(restored.sessions.map(\.id) == [target])
    }

    @Test("A delayed move preserves the original room's notes only for the same live window", arguments: ["moved", "closed", "replaced"])
    func agentTabMoveDelayedReadback(_ outcome: String) throws {
        let store = HostResourceRoomStore(), source = UUID(), target = UUID()
        let original = pane(session: source)
        store.update([original])
        _ = try store.reserve(source)
        // Cached read before the next successful tmux refresh.
        store.update([original])
        store.retainResources(in: [], roomsWithNotes: [source])
        store.release(source)
        var identity = try #require(original.workspaceIdentity)
        if outcome == "replaced" {
            identity.serverID = "2:2"
        }
        store.update(outcome == "closed" ? [] : [pane(session: target, name: "other", moving: identity)])
        store.retainResources(in: [], roomsWithNotes: [source])
        #expect(store.sessions.contains { $0.id == source } == (outcome == "moved"))
    }

    @Test("Orbie resource-only sessions keep ownership after their last terminal closes")
    func resourceOnlyOrbieOwnership() throws {
        let store = HostResourceRoomStore(), id = UUID(), owner = UUID()
        let pane = PaneInfo(
            paneId: "%1",
            target: "TeamRoom:0.0",
            sessionName: "TeamRoom",
            windowIndex: 0,
            paneIndex: 0,
            command: "zsh",
            currentPath: "/tmp",
            width: 80,
            height: 24,
            isActive: true,
            workspaceIdentity: .init(serverID: "1:1", sessionID: id, windowID: UUID(), paneID: UUID()),
            orbieHostID: owner
        )
        store.update([pane])
        store.retainResources(in: [id])
        store.update([])
        let retained = try store.resolve(id)
        #expect(retained.orbieHostID == owner)
        #expect(LocalRoom.groupWindows([], resources: [retained]).first?.isOrbie == true)
    }

    func pane(session: UUID, name: String = "work", directory: String = "/tmp", moving: WorkspacePaneIdentity? = nil) -> PaneInfo {
        var identity = moving ?? WorkspacePaneIdentity(serverID: "1:1", sessionID: session, windowID: UUID(), paneID: UUID())
        identity.sessionID = session
        return .init(
            paneId: "%1",
            target: "\(name):0.0",
            sessionName: name,
            windowIndex: 0,
            tmuxWindowId: "@1",
            paneIndex: 0,
            command: "zsh",
            currentPath: directory,
            width: 80,
            height: 24,
            isActive: true,
            workspaceIdentity: identity
        )
    }

    @Test("Missing directories retain only the same session's known directory", arguments: ["", "relative"])
    func missingDirectoryPreservesKnown(directory: String) throws {
        let store = HostResourceRoomStore(), id = UUID()
        store.update([pane(session: id, directory: "/original")])
        store.update([pane(session: id, name: "renamed", directory: directory)])
        #expect(try store.resolve(id).directory == "/original")
        #expect(try store.resolve(id).name == "renamed")
        store.update([pane(session: id, name: "renamed", directory: "/current")])
        #expect(try store.resolve(id).directory == "/current")
    }

    @Test("An unavailable first pane does not hide another pane's valid directory", arguments: [false, true])
    func availablePaneDirectory(reverse: Bool) throws {
        let store = HostResourceRoomStore(), id = UUID()
        store.restore([.init(id: id, name: "work", directory: "/previous")])
        let panes = [pane(session: id, directory: ""), pane(session: id, directory: "/current")]
        store.update(reverse ? Array(panes.reversed()) : panes)
        #expect(try store.resolve(id).directory == "/current")
    }

    @Test("Unknown directories wait for a saved identity and never adopt a same-named session")
    func unknownDirectoryWaitsForIdentity() throws {
        let store = HostResourceRoomStore(), old = UUID(), current = UUID()
        store.update([pane(session: old, directory: "/old")])
        store.retainResources(in: [old])
        store.update([pane(session: current, directory: "")])
        #expect(throws: FileBrowserError.self) { try store.resolve(current) }
        #expect(try store.resolve(old).name != "work")
        #expect(try store.resolve(old).directory == "/old")
        store.restore([.init(id: current, name: "work", directory: "/saved")])
        store.retainResources(in: [old])
        #expect(try store.resolve(current).directory == "/saved")
        #expect(try store.resolve(current).name == "work")
    }

    @Test
    func resourceKeepsSessionAfterLastTerminal() throws {
        let store = HostResourceRoomStore()
        let id = UUID()
        store.update([pane(session: id)])
        store.retainResources(in: [id])
        store.update([])
        #expect(try store.resolve(id).name == "work")
        #expect(LocalRoom.groupWindows([], resources: store.sessions).first?.windows.isEmpty == true)
        store.retainResources(in: [])
        #expect(store.sessions.isEmpty)
    }

    @Test
    func reusedNameDoesNotAdoptOldResources() throws {
        let store = HostResourceRoomStore()
        let old = UUID(), current = UUID()
        store.update([pane(session: old)])
        store.retainResources(in: [old])
        store.update([pane(session: current)])
        #expect(try store.resolve(current).name == "work")
        #expect(try store.resolve(old).name != "work")
        #expect(store.sessions.count == 2)
    }

    @Test
    func restoredResourceSessionWithReusedNameRetainsItsOwnIdentity() throws {
        let store = HostResourceRoomStore(), old = UUID(), current = UUID()
        store.update([pane(session: current)])
        store.restore([.init(id: old, name: "work", directory: "/old")])
        let restored = try store.resolve(old)
        #expect(restored.id == old && restored.name != "work")
        let files = HostFileTabService()
        let saved = HostFileTab(sessionName: "work", initialDirectory: "/old", resourceSessionID: old)
        files.restoreIndependent([saved], sessions: store.sessions)
        #expect(files.tabs.first?.id == saved.id)
        #expect(files.tabs.first?.sessionName == restored.name)
        #expect(try store.resolve(current).name == "work")
    }

    @Test
    func asynchronousOpenReservesIdentityButCloseInvalidatesIt() throws {
        let store = HostResourceRoomStore()
        let id = UUID()
        store.update([pane(session: id)])
        _ = try store.reserve(id)
        store.update([])
        #expect(try store.resolve(id).id == id)
        store.remove(id)
        #expect(throws: FileBrowserError.self) { try store.resolve(id) }
        store.release(id)
        #expect(store.sessions.isEmpty)
    }

    @Test
    func everyManualOpenIsNewAndSurvivesSourceRemoval() throws {
        let service = HostFileTabService()
        let session = ResourceRoom(id: UUID(), name: "work", directory: "/tmp")
        let first = try service.open(session: session)
        let second = try service.open(session: session)
        #expect(first.id != second.id)
        #expect(first.sourcePaneID == nil && first.windowID == nil)
        service.updateRoutes([])
        #expect(service.tabs.count == 2)
        let restored = HostFileTabService()
        restored.restoreIndependent(service.tabs, sessions: [session])
        #expect(restored.tabs == service.tabs)
        service.closeSession(session.id)
        #expect(service.tabs.isEmpty)
    }

    @Test
    func followingFileLinkDoesNotRebindIndependentFiles() {
        let descriptor = HostFileTab(sessionName: "work", isPrimary: false, initialDirectory: "/tmp", resourceSessionID: UUID())
        let tab = FileBrowserTab(hostTab: descriptor)
        tab.restoreSourcePane("%7")
        let tabs = RoomFileTabsState()
        tabs.directoryTabs[tab.id] = tab
        let order: [TabDragPayload] = [.window("@1"), .file(tab.id), .window("@2")]
        for paneID in ["%7", "%8"] {
            tab.openTerminalFile(.init(directory: "/host/output", file: "/host/output/report.md"), paneID: paneID)
            #expect(tab.sourcePaneID == nil)
            #expect(tab.hostTab == descriptor)
            #expect(tab.path == "/host/output")
            #expect(tab.selectedFile == "/host/output/report.md")
            #expect(tabs.groupedTabOrder(order, paneOrder: ["%7", "%8"]) == order)
        }
    }

    @Test
    func legacyWireCatalogExcludesIndependentResources() throws {
        struct Legacy: Decodable {
            struct File: Decodable { let windowID: String
                let sourcePaneID: String
            }

            let fileTabs: [File]
        }
        let session = ResourceRoom(id: UUID(), name: "work", directory: "/tmp")
        let linked = HostFileTab(sessionName: "work", windowID: "@1", sourcePaneID: "%1", isPrimary: true, initialDirectory: "/tmp")
        let independent = HostFileTab(sessionName: "work", isPrimary: false, initialDirectory: "/tmp", resourceSessionID: session.id)
        let state = SessionStateMessage(pairId: "host", paneStates: [:], fileTabs: [linked], independentResources: .init(rooms: [session], files: [independent]))
        let data = try JSONEncoder().encode(state)
        #expect(try JSONDecoder().decode(Legacy.self, from: data).fileTabs.count == 1)
        let decoded = try JSONDecoder().decode(SessionStateMessage.self, from: data)
        #expect(decoded.fileTabs?.count == 2)
        #expect(decoded.withPairId("other").fileTabs?.count == 2)
        #expect(decoded.independentResources?.rooms == [session])
    }

    @Test
    func topLevelResourcesRetainMixedOrder() {
        let tabs = RoomFileTabsState()
        let file = HostFileTab(sessionName: "work", isPrimary: false, initialDirectory: "/tmp", resourceSessionID: UUID())
        tabs.directoryTabs[file.id] = .init(hostTab: file)
        let order: [TabDragPayload] = [.window("@1"), .file(file.id), .window("@2")]
        #expect(tabs.groupedTabOrder(order, paneOrder: ["%1"]) == order)
        #expect(tabs.canReorder(.file(file.id), before: .window("@1")))
    }

    @Test
    func restoringLinkedOrderKeepsTopLevelWindowsInPlace() {
        let tabs = RoomFileTabsState()
        let first = UUID(), delayed = UUID(), second = UUID()
        tabs.tabOrder = [.window("@1"), .file(first), .window("@2"), .browser(delayed), .file(second)]
        tabs.restoreLinkedTabOrder([.file(second), .browser(delayed), .file(first)])
        #expect(tabs.tabOrder == [.window("@1"), .file(second), .window("@2"), .browser(delayed), .file(first)])
        tabs.recordVisibleTabOrder([.window("@1"), .file(first), .window("@2"), .file(second)])
        #expect(tabs.tabOrder == [.window("@1"), .file(first), .window("@2"), .browser(delayed), .file(second)])
    }

    @Test
    func closedSessionCannotBeResurrectedByLateSnapshot() throws {
        let store = HostResourceRoomStore(), id = UUID()
        let live = pane(session: id)
        store.update([live])
        store.beginClosing(id)
        #expect(throws: FileBrowserError.self) { try store.reserve(id) }
        store.remove(id)
        store.update([live])
        #expect(store.sessions.isEmpty)
    }

    @Test
    func independentFileCanDetachWithoutAnyTerminalAndReturn() throws {
        let windows = DetachedTerminalWindows()
        let descriptor = HostFileTab(sessionName: "work", isPrimary: false, initialDirectory: "/tmp", resourceSessionID: UUID())
        let tabs = windows.mainTabs.tabs(hostID: "host", session: "work")
        tabs.openFileTabs = [.init(id: descriptor.id, path: "/tmp", directoryPath: "/", isDirectory: true)]
        tabs.directoryTabs[descriptor.id] = .init(hostTab: descriptor)
        tabs.tabOrder = [.file(descriptor.id)]
        let drag = WorkbenchTabDrag(workspaceID: nil, hostID: "host", sessionName: "work", tab: .file(descriptor.id))
        let workspace = try #require(windows.detach(drag, anchor: nil, position: nil, session: { _ in nil }))
        #expect(workspace.hostID == "host" && workspace.members.isEmpty && workspace.anchor == nil)
        #expect(workspace.tabs.remote.values.first?.directoryTabs[descriptor.id] != nil)
        #expect(windows.returnToMain(.init(workspaceID: workspace.id, hostID: "host", sessionName: "work", tab: .file(descriptor.id)), anchor: nil, session: { _ in nil }))
        #expect(tabs.directoryTabs[descriptor.id]?.hostTab == descriptor)
        #expect(windows.mainTabs.restoredSelection?.sessionName == "work")
    }

    @Test
    func resourceCatalogResolvesSessionWithoutInventingPane() throws {
        let resource = ResourceRoom(id: UUID(), name: "work", directory: "/tmp")
        let state = SessionStateMessage(pairId: "host", paneStates: [:], workspaceIdentity: .init(hostID: UUID(), serverID: nil), independentResources: .init(rooms: [resource]))
        let catalog = try #require(ViewerWorkspaceCatalog(state: state))
        let reference = try #require(catalog.reference(sessionName: "work"))
        #expect(catalog.sessionName(for: reference) == "work")
        #expect(catalog.resolve(reference) == nil)
    }
}

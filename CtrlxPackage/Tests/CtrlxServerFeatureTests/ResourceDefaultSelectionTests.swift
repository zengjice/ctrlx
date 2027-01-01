@testable import CtrlxCore
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
struct ResourceDefaultSelectionTests {
    @Test("Human Files default order stays in the Files group after terminals and survives a fresh layout store", arguments: [false, true])
    func humanFilesDefaultOrder(savedOrder: Bool) throws {
        try withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let session = UUID(), terminal = RoomTabID.window(UUID()), agentFile = RoomTabID.file(UUID())
            let first = UUID(), second = UUID(), browser = RoomTabID.browser(UUID()), oldFile = RoomTabID.file(UUID())
            let initial = [terminal, browser, agentFile, oldFile]
            if savedOrder {
                @Dependency(PreferencesService.self) var preferences
                try preferences.setData(JSONEncoder().encode([session: RoomTabLayout(order: initial, revision: 7)]), "sessionTabLayouts")
            }
            let store = HostRoomTabLayouts()
            let firstCatalog = initial + [.file(first)]
            try store.placeNewHumanFile(first, sessionID: session, catalog: firstCatalog, humanFiles: [oldFile, .file(first)])
            #expect(store.snapshot(sessionID: session, catalog: firstCatalog).order == [terminal, browser, agentFile, oldFile, .file(first)])
            #expect(store.snapshot(sessionID: session, catalog: firstCatalog).supportsResourceKindGroups == true)
            let catalog = firstCatalog + [.file(second)]
            try store.placeNewHumanFile(second, sessionID: session, catalog: catalog, humanFiles: [oldFile, .file(first), .file(second)])
            let restored = HostRoomTabLayouts().snapshot(sessionID: session, catalog: catalog)
            #expect(restored.order == [terminal, browser, agentFile, oldFile, .file(first), .file(second)])
            // Later manual moves must still win until another tab is opened.
            var dragged = restored
            let moved = dragged.apply(.move(.file(first), before: nil), catalog: catalog)
            #expect(moved)
            #expect(dragged.order.last == .file(first))
        }
    }

    @Test("Mac Host and Viewer catalogs do not select Files over an available terminal", arguments: [nil, "viewer-host"] as [String?], [false, true])
    func catalogPreservesTerminal(hostID: String?, independent: Bool) {
        let manager = DetachedTerminalWindows()
        let file = HostFileTab(
            sessionName: "work", windowID: independent ? nil : "@1", sourcePaneID: independent ? nil : "%1",
            initialDirectory: "/host", resourceSessionID: independent ? UUID() : nil
        )
        manager.syncFileTabs(hostID: hostID, descriptors: [file], sessionWindows: ["work": ["@1"]])
        let tabs = manager.mainTabs.tabs(hostID: hostID, session: "work")
        #expect(tabs.selectedFileTabId == nil)
        tabs.selectedFileTabId = file.id
        manager.syncFileTabs(hostID: hostID, descriptors: [file], sessionWindows: ["work": ["@1"]])
        #expect(tabs.selectedFileTabId == file.id)
    }
}

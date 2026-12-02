import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@Suite("Orbie session ordering across Viewers")
struct OrbieSessionOrderingTests {
    @Test(arguments: SidebarSortMode.allCases, [false, true])
    func ownedSessionStaysLast(mode: SidebarSortMode, resourcesOnly: Bool) throws {
        let owner = UUID()
        let panes = ["Orbie", "project", "TeamRoom"].enumerated().compactMap { index, name -> PaneState? in
            if resourcesOnly && name == "TeamRoom" {
                return nil
            }
            return PaneState(
                paneId: "%\(index)",
                sessionName: name,
                agentSession: .init(paneId: "%\(index)", state: name == "TeamRoom" ? .doneWorking(summary: "Finished") : .idle),
                orbieHostID: name == "TeamRoom" ? owner : nil
            )
        }
        let resources: [ResourceRoom] = resourcesOnly ? [.init(id: UUID(), name: "TeamRoom", directory: "/tmp", orbieHostID: owner)] : []
        let sessions = RemoteRoom.groupWindows(TmuxWindow.groupPanes(panes), resources: resources)
        func order(_ preferred: [String]) -> [String] {
            RoomSortData.sortedRemoteRooms(
                sessions,
                mode: mode,
                sidebarFields: [.sessionName],
                sidebarTerminalFields: [.sessionName],
                homeDirectory: nil,
                preferredSessionNames: preferred
            ).map(\.sessionName)
        }
        #expect(order([]).last == "TeamRoom")
        #expect(order(["TeamRoom", "project", "Orbie"]) == ["project", "Orbie", "TeamRoom"])
        let old = try JSONDecoder().decode(ResourceRoom.self, from: Data("{\"id\":\"\(UUID())\",\"name\":\"Orbie\",\"directory\":\"/tmp\"}".utf8))
        #expect(old.orbieHostID == nil)
    }
}

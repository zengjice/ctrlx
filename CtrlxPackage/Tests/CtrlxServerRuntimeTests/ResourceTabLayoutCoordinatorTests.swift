import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerRuntime

@MainActor
@Suite("AppCoordinator resource-kind tab layout and sourceRoomID attribution")
struct ResourceTabLayoutCoordinatorTests {
    @Test("handleResourceTab propagates sourceRoomID on Files and editRoomTabLayout moves automatic resource:files group")
    func filesSourceRoomIDAndResourceKindGroupMove() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            let session = ResourceRoom(id: UUID(), name: "work", directory: "/tmp")
            let roomID = UUID()
            coordinator.resourceRooms.restore([session])
            coordinator.resourceRooms.retainResources(in: [session.id])

            let roomFileResp = try await coordinator.handleResourceTab(
                .init(sessionID: session.id, operation: .open(kind: .files, location: "/tmp"), sourceRoomID: roomID)
            )
            let roomFile = try #require(roomFileResp.file)
            #expect(roomFile.sourceRoomID == roomID)
            #expect(roomFile.sourcePaneID == nil)

            let folderFileResp = try await coordinator.handleResourceTab(
                .init(sessionID: session.id, operation: .open(kind: .files, location: "/tmp"))
            )
            let folderFile = try #require(folderFileResp.file)
            #expect(folderFile.sourceRoomID == nil)
            #expect(folderFile.id != roomFile.id)

            // Snapshot advertises supportsResourceKindGroups and keeps both files in catalog
            let initialLayout = try #require(coordinator.sharedSessionTabLayouts[session.id])
            #expect(initialLayout.supportsResourceKindGroups == true)
            #expect(initialLayout.order == [.file(roomFile.id), .file(folderFile.id)])

            // Creating a manual group of two files and then moving automatic Files group works with resource:files key
            let thirdFileResp = try await coordinator.handleResourceTab(
                .init(sessionID: session.id, operation: .open(kind: .files, location: "/tmp"))
            )
            let thirdFile = try #require(thirdFileResp.file)
            try await coordinator.editRoomTabLayout(
                EditRoomTabLayout(
                    sessionID: session.id,
                    edit: .group(.file(roomFile.id), with: [.file(folderFile.id)])
                )
            )
            let afterGroup = try #require(coordinator.sharedSessionTabLayouts[session.id])
            #expect(afterGroup.groups[.file(roomFile.id)] != nil)
            #expect(afterGroup.groups[.file(roomFile.id)] == afterGroup.groups[.file(folderFile.id)])
            #expect(afterGroup.groups[.file(thirdFile.id)] == nil)

            // Move the automatic resource:files group ([thirdFile]) before the manual group
            try await coordinator.editRoomTabLayout(
                EditRoomTabLayout(
                    sessionID: session.id,
                    edit: .moveGroup(
                        [.file(thirdFile.id)],
                        before: .file(folderFile.id),
                        groupID: nil,
                        sourcePaneID: ResourceTabKind.files.autoGroupKey
                    ),
                    initialOrder: [.file(folderFile.id), .file(roomFile.id), .file(thirdFile.id)],
                    initialOrderRevision: afterGroup.revision
                )
            )
            let afterMove = try #require(coordinator.sharedSessionTabLayouts[session.id])
            #expect(afterMove.ordersGroups == true)
            #expect(afterMove.order.first == .file(thirdFile.id))
        }
    }
}

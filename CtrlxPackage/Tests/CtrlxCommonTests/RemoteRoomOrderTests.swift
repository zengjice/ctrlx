import Foundation
import Testing
@testable import CtrlxCommon

@Suite("Remote session order")
struct RemoteRoomOrderTests {
    @Test("Stored names rank known sessions and append new sessions in host order")
    func appliesStoredOrder() {
        let hostOrder = ["beta", "alpha", "new-two", "new-one"]

        let ordered = RemoteRoomOrder.applying(
            ["stale", "alpha", "alpha", "beta"],
            to: hostOrder,
            sessionName: { $0 }
        )

        #expect(ordered == ["alpha", "beta", "new-two", "new-one"])
    }

    @Test("Empty preference preserves host order")
    func preservesHostOrder() {
        let hostOrder = ["beta", "alpha"]
        #expect(RemoteRoomOrder.applying([], to: hostOrder, sessionName: { $0 }) == hostOrder)
    }

    @Test("Move coordinates match collection move semantics")
    func movesRows() {
        let names = ["a", "b", "c", "d"]

        #expect(RemoteRoomOrder.moving(names, fromOffsets: [1], toOffset: 4) == ["a", "c", "d", "b"])
        #expect(RemoteRoomOrder.moving(names, fromOffsets: [3], toOffset: 1) == ["a", "d", "b", "c"])
        #expect(RemoteRoomOrder.moving(names, fromOffsets: [1, 2], toOffset: 4) == ["a", "d", "b", "c"])
    }

    @Test("Invalid move is ignored")
    func ignoresInvalidMove() {
        let names = ["a", "b"]
        #expect(RemoteRoomOrder.moving(names, fromOffsets: [7], toOffset: 0) == names)
    }

    @Test("Rename preserves rank without creating duplicates")
    func replacesRenamedSession() {
        #expect(RemoteRoomOrder.replacing("old", with: "new", in: ["a", "old", "b"]) == ["a", "new", "b"])
        #expect(RemoteRoomOrder.replacing("old", with: "new", in: ["old", "new"]) == ["new"])
    }

    @Test("Normalization removes empty and duplicate names")
    func normalizesNames() {
        #expect(RemoteRoomOrder.normalized(["a", "", "b", "a"]) == ["a", "b"])
    }
}

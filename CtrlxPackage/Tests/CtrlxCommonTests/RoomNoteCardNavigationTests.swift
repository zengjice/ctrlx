import CoreGraphics
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

struct RoomNoteCardNavigationTests {
    @Test("Grid navigation moves across rows and columns cleanly", arguments: [1, 2, 3])
    func gridArrowMovement(columns: Int) throws {
        let count = columns * 2 + 1
        var index = 0
        for expected in 1..<count {
            index = try #require(RoomNoteCardNavigation.move(from: index, direction: .right, count: count, columns: columns))
            #expect(index == expected)
        }
        // Clamped at the end.
        #expect(RoomNoteCardNavigation.move(from: count - 1, direction: .right, count: count, columns: columns) == count - 1)
        for expected in (0..<(count - 1)).reversed() {
            index = try #require(RoomNoteCardNavigation.move(from: index, direction: .left, count: count, columns: columns))
            #expect(index == expected)
        }
        #expect(RoomNoteCardNavigation.move(from: 0, direction: .left, count: count, columns: columns) == 0)

        // Down from row 0 advances by `columns`; down from a full row into a partial final row lands on the last card.
        #expect(RoomNoteCardNavigation.move(from: 0, direction: .down, count: count, columns: columns) == min(columns, count - 1))
        if columns > 1 {
            let secondRowEnd = columns * 2 - 1
            #expect(RoomNoteCardNavigation.move(from: secondRowEnd, direction: .down, count: count, columns: columns) == count - 1)
            #expect(RoomNoteCardNavigation.move(from: count - 1, direction: .up, count: count, columns: columns) == count - 1 - columns)
        }
    }

    @Test("Adaptive column counts match narrow iPhone, compact Mac, and wide Mac widths")
    func adaptiveColumns() {
        #expect(RoomNoteCardNavigation.columns(for: 375) == 1)
        #expect(RoomNoteCardNavigation.columns(for: 520) == 2)
        #expect(RoomNoteCardNavigation.columns(for: 760) == 3)
        #expect(RoomNoteCardNavigation.columns(for: 120) == 1)
    }

    @Test("Empty, single-item, and invalid-column inputs stay bounded")
    func boundaryLists() {
        #expect(RoomNoteCardNavigation.move(from: 0, direction: .right, count: 0, columns: 2) == nil)
        #expect(RoomNoteCardNavigation.move(from: 0, direction: .right, count: 4, columns: 0) == nil)
        #expect(RoomNoteCardNavigation.move(from: 0, direction: .right, count: 1, columns: 2) == 0)
        #expect(RoomNoteCardNavigation.move(from: 0, direction: .left, count: 1, columns: 2) == 0)
        #expect(RoomNoteCardNavigation.move(from: 0, direction: .up, count: 1, columns: 2) == 0)
        #expect(RoomNoteCardNavigation.move(from: 0, direction: .down, count: 1, columns: 2) == 0)
    }
}

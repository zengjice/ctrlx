import Foundation
import Testing
@testable import CtrlxCommon

struct RoomNoteCardNavigationTests {
    @Test("Horizontal swipes select one adjacent card and cross page boundaries", arguments: [1, 3, 7])
    func adjacentCards(pageSize: Int) throws {
        let count = pageSize * 2 + 2
        var selection = RoomNoteCardNavigation.Selection(index: 0, page: 0)
        let next = try #require(RoomNoteCardNavigation.startDirection(translation: .init(x: -12, y: 1), elapsed: 0.1))
        #expect(next == .next)
        #expect(RoomNoteCardNavigation.completes(translation: .init(x: -400, y: 8), startedDirection: next))
        for expected in 1..<count {
            selection = try #require(RoomNoteCardNavigation.move(from: selection.index, by: next.rawValue, count: count, pageSize: pageSize))
            #expect(selection.index == expected && selection.page == expected / pageSize)
        }
        #expect(RoomNoteCardNavigation.move(from: selection.index, by: 1, count: count, pageSize: pageSize) == selection)
        let previous = try #require(RoomNoteCardNavigation.startDirection(translation: .init(x: 12, y: 1), elapsed: 0.1))
        #expect(previous == .previous)
        for expected in (0..<(count - 1)).reversed() {
            selection = try #require(RoomNoteCardNavigation.move(from: selection.index, by: previous.rawValue, count: count, pageSize: pageSize))
            #expect(selection.index == expected && selection.page == expected / pageSize)
        }
        #expect(RoomNoteCardNavigation.move(from: 0, by: -1, count: count, pageSize: pageSize) == selection)
    }

    @Test("Taps, vertical sheet drags and ambiguous diagonals do not start card navigation", arguments: [
        CGPoint.zero, CGPoint(x: 1, y: 40), CGPoint(x: -2, y: -50), CGPoint(x: 20, y: 20), CGPoint(x: -30, y: 20),
    ])
    func preservesOtherGestures(translation: CGPoint) {
        #expect(RoomNoteCardNavigation.startDirection(translation: translation, elapsed: 0.1) == nil)
    }

    @Test("Long-press menus keep their gestures", arguments: [0.3, 0.5, 1.0])
    func preservesLongPress(elapsed: TimeInterval) {
        #expect(RoomNoteCardNavigation.startDirection(translation: .init(x: -15, y: 1), elapsed: elapsed) == nil)
    }

    @Test("A short, reversed or vertical finish does not switch cards", arguments: [RoomNoteCardNavigation.Direction.previous, .next])
    func deliberateFinish(direction: RoomNoteCardNavigation.Direction) {
        let sign = CGFloat(-direction.rawValue)
        #expect(!RoomNoteCardNavigation.completes(translation: .init(x: sign * 39, y: 0), startedDirection: direction))
        #expect(RoomNoteCardNavigation.completes(translation: .init(x: sign * 40, y: 4), startedDirection: direction))
        #expect(!RoomNoteCardNavigation.completes(translation: .init(x: sign * -80, y: 0), startedDirection: direction))
        #expect(!RoomNoteCardNavigation.completes(translation: .init(x: sign * 40, y: 60), startedDirection: direction))
    }

    @Test("Empty and single-note lists stay bounded; the final page can be partial")
    func smallLists() {
        #expect(RoomNoteCardNavigation.move(from: 0, by: 1, count: 0, pageSize: 3) == nil)
        #expect(RoomNoteCardNavigation.move(from: 0, by: 1, count: 1, pageSize: 3) == .init(index: 0, page: 0))
        #expect(RoomNoteCardNavigation.move(from: 0, by: -1, count: 1, pageSize: 3) == .init(index: 0, page: 0))
        #expect(RoomNoteCardNavigation.move(from: 2, by: 1, count: 4, pageSize: 3) == .init(index: 3, page: 1))
        #expect(RoomNoteCardNavigation.move(from: 3, by: -1, count: 4, pageSize: 3) == .init(index: 2, page: 0))
        #expect(RoomNoteCardNavigation.move(from: 0, by: 1, count: 4, pageSize: 0) == nil)
    }
}

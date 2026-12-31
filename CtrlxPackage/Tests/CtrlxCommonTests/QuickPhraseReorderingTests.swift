import CtrlxNetworking
import Dependencies
import Foundation
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@MainActor
@Suite("Quick phrase drag ordering")
struct QuickPhraseReorderingTests {
    private func store(_ preferences: PreferencesService = .inMemory()) -> QuickPhraseStore {
        withDependencies { $0[PreferencesService.self] = preferences } operation: { QuickPhraseStore() }
    }

    private func populated(_ preferences: PreferencesService = .inMemory()) throws -> QuickPhraseStore {
        let library = store(preferences)
        for text in ["one", "two", "three"] {
            try library.add(text)
        }
        return library
    }

    @Test("Moves in both directions persist without changing IDs, text, keys or records")
    func persistence() throws {
        let preferences = PreferencesService.inMemory()
        let library = try populated(preferences)
        let original = library.phrases, records = library.records
        #expect(try library.move(original[0].id, to: original[2].id))
        #expect(library.phrases == [original[1], original[2], original[0]])
        #expect(store(preferences).phrases == library.phrases)
        #expect(try library.move(original[0].id, to: original[1].id))
        #expect(library.phrases == original)
        #expect(library.records == records)
        #expect(library.ordering?.revision == 2)
        #expect(store(preferences).ordering == library.ordering)
        #expect(library.phrases[0].keys == [.text("one"), .delay(200), .enter])
    }

    @Test("Self drops and stale IDs do not write or notify")
    func noOp() throws {
        let library = try populated()
        var changes = 0
        let observer = library.observe { changes += 1 }
        defer { library.removeObserver(observer) }
        let id = library.phrases[0].id
        #expect(try !library.move(id, to: id))
        #expect(try !library.move(UUID(), to: id))
        #expect(try !library.move(id, to: UUID()))
        #expect(library.ordering == nil)
        #expect(changes == 0)
        #expect(try library.move(id, to: library.phrases[1].id))
        #expect(changes == 1)
    }

    @Test(
        "The numbered target position matches the final slot in either direction",
        arguments: 0..<6,
        0..<6
    )
    func targetPosition(source: Int, destination: Int) throws {
        let library = store()
        for index in 0..<6 {
            try library.add("phrase \(index)")
        }
        let original = library.phrases
        let targetIndex = try #require(library.phrases.firstIndex { $0.id == original[destination].id })
        #expect(library.ordering == nil)
        let changed = try library.move(original[source].id, to: original[destination].id)
        #expect(changed == (source != destination))
        #expect(library.phrases[targetIndex].id == original[source].id)
        #expect(library.phrases.count == original.count)
    }

    @Test("The drop edge determines which side of the phrase receives the move")
    func insertionEdges() throws {
        let library = try populated()
        let a = library.phrases[0], b = library.phrases[1], c = library.phrases[2]
        #expect(try !library.move(a.id, to: b.id, side: .before))
        #expect(library.ordering == nil)
        #expect(try library.move(c.id, to: a.id, side: .after))
        #expect(library.phrases == [a, c, b])
        #expect(try library.move(a.id, to: b.id, side: .after))
        #expect(library.phrases == [c, b, a])
        #expect(try library.move(b.id, to: c.id, side: .before))
        #expect(library.phrases == [b, c, a])
    }

    private struct OldLibrary: Codable {
        let version: Int
        let records: [QuickPhraseRecord]
    }

    @Test("Existing v2 storage loads; drag order upgrades storage without mutating records")
    func legacyStorage() throws {
        let preferences = PreferencesService.inMemory()
        let records = [
            QuickPhraseRecord(id: UUID(), order: 0, text: "one"),
            QuickPhraseRecord(id: UUID(), order: 1, text: "two"),
        ]
        let data = try JSONEncoder().encode(OldLibrary(version: 2, records: records))
        preferences.setData(data, QuickPhraseStore.syncStorageKey)
        let library = store(preferences)
        #expect(library.loadError == nil)
        #expect(library.phrases.map(\.text) == ["one", "two"])
        #expect(preferences.data(QuickPhraseStore.syncStorageKey) == data)
        try library.move(records[1].id, to: records[0].id)
        let saved = try #require(preferences.data(QuickPhraseStore.syncStorageKey))
        #expect(try JSONDecoder().decode(OldLibrary.self, from: saved).version == 3)
        #expect(try JSONDecoder().decode(OldLibrary.self, from: saved).records == records)
        #expect(store(preferences).phrases.map(\.text) == ["two", "one"])
    }

    @Test("New phrases append; reordered aliases remain deduplicated and delete together")
    func aliasesAndAdditions() throws {
        let library = try populated(), peer = store()
        try peer.add("one")
        try library.merge(peer.records)
        let one = try #require(library.phrases.first { $0.text == "one" })
        try library.move(one.id, to: library.phrases[2].id)
        #expect(library.phrases.map(\.text) == ["two", "three", "one"])
        #expect(library.ordering?.phraseIDs.count == 4)
        try library.add("four")
        #expect(library.phrases.map(\.text) == ["two", "three", "one", "four"])
        try library.remove(one.id)
        try library.merge(peer.records)
        #expect(library.phrases.map(\.text) == ["two", "three", "four"])
    }

    @Test("Concurrent offline orders converge in either merge order with no duplicate entries")
    func concurrency() throws {
        let a = try populated(), b = store()
        try b.merge(a.records)
        let original = a.phrases
        try a.move(original[0].id, to: original[2].id)
        try b.move(original[2].id, to: original[0].id)
        let aOrder = try #require(a.ordering), bOrder = try #require(b.ordering)
        let expected = aOrder.isNewer(than: bOrder) ? a.phrases : b.phrases
        try a.merge(b.records, ordering: bOrder)
        try b.merge(a.records, ordering: aOrder)
        #expect(a.phrases == expected)
        #expect(a.phrases == b.phrases)
        #expect(a.ordering == b.ordering)
        let winner = a.ordering
        try a.merge(b.records, ordering: bOrder)
        try b.merge(a.records, ordering: aOrder)
        #expect(a.ordering == winner)
        #expect(b.ordering == winner)
        try b.move(b.phrases[0].id, to: b.phrases[1].id)
        #expect(b.ordering?.revision == 2)
        try a.merge(b.records, ordering: b.ordering)
        #expect(a.phrases == b.phrases)
    }

    @Test("Stale snapshots and legacy record-only peers cannot reset an existing order")
    func staleSnapshots() throws {
        let library = try populated()
        let original = library.phrases, records = library.records
        try library.move(original[0].id, to: original[2].id)
        let stale = library.ordering
        try library.move(original[0].id, to: original[1].id)
        let current = library.ordering
        try library.merge(records, ordering: stale)
        try library.merge(records)
        #expect(library.ordering == current)
        #expect(library.phrases == original)
    }

    @Test("Concurrent deletion and sorting preserve tombstones")
    func deletion() throws {
        let a = try populated(), b = store()
        try b.merge(a.records)
        let original = a.phrases
        try a.move(original[0].id, to: original[2].id)
        try b.remove(original[0].id)
        let staleRecords = a.records
        try a.merge(b.records)
        try b.merge(staleRecords, ordering: a.ordering)
        #expect(a.phrases.map(\.text) == ["two", "three"])
        #expect(b.phrases == a.phrases)
        #expect(a.records == b.records)
    }

    @Test("Malformed orders fail atomically and cannot overwrite persisted data")
    func invalidOrdering() throws {
        let preferences = PreferencesService.inMemory()
        let library = try populated(preferences)
        let original = library.phrases, saved = preferences.data(QuickPhraseStore.syncStorageKey)
        for ordering in [
            QuickPhraseOrdering(revision: -1, phraseIDs: [original[0].id]),
            QuickPhraseOrdering(revision: 0, phraseIDs: [original[0].id]),
            QuickPhraseOrdering(revision: Int.max, phraseIDs: [original[0].id]),
            QuickPhraseOrdering(revision: 1, phraseIDs: [original[0].id, original[0].id]),
            QuickPhraseOrdering(revision: 1, phraseIDs: [UUID()]),
        ] {
            #expect(throws: (any Error).self) { try library.merge(library.records, ordering: ordering) }
            #expect(library.phrases == original)
            #expect(library.ordering == nil)
            #expect(preferences.data(QuickPhraseStore.syncStorageKey) == saved)
        }
        try library.move(original[0].id, to: original[2].id)
        let valid = try #require(library.ordering)
        let invalid = QuickPhraseOrdering(revision: valid.revision, id: valid.id, phraseIDs: [])
        #expect(throws: (any Error).self) { try library.merge(library.records, ordering: invalid) }
        #expect(library.ordering == valid)
    }

    @Test("The sync size bound includes ordering metadata")
    func capacity() throws {
        let library = store()
        let id = UUID(), secondID = UUID()
        let base = [
            QuickPhraseRecord(id: id, order: 0, text: ""),
            QuickPhraseRecord(id: secondID, order: 1, text: "two"),
        ]
        let overhead = try JSONEncoder().encode(OldLibrary(version: 2, records: base)).count
        let records = [QuickPhraseRecord(id: id, order: 0, text: String(repeating: "a", count: 512 * 1_024 - overhead - 10)), base[1]]
        try library.merge(records)
        #expect(throws: QuickPhraseStore.SyncError.self) { try library.move(id, to: secondID) }
        #expect(library.ordering == nil)
        #expect(library.records == records)
    }

    private struct OldMessage: Codable {
        let senderEpoch: UUID
        let recipientEpoch: UUID
        let enabled: Bool
        let records: [QuickPhraseRecord]?
    }

    @Test("Ordering is additive on the wire; legacy messages decode without it")
    func wireCompatibility() throws {
        let library = try populated()
        try library.move(library.phrases[0].id, to: library.phrases[2].id)
        let message = QuickPhraseSyncMessage(
            senderEpoch: UUID(),
            recipientEpoch: UUID(),
            enabled: true,
            records: library.records,
            ordering: library.ordering
        )
        let data = try JSONEncoder().encode(message)
        #expect(try JSONDecoder().decode(QuickPhraseSyncMessage.self, from: data) == message)
        let old = try JSONDecoder().decode(OldMessage.self, from: data)
        #expect(old.records == library.records)
        let legacy = try JSONDecoder().decode(QuickPhraseSyncMessage.self, from: JSONEncoder().encode(old))
        #expect(legacy.ordering == nil)
        #expect(legacy.records == library.records)
    }

    @Test("Two-column standard layout uses horizontal reorder; accessibility single-column switches to vertical")
    func gridLayoutColumnsAndReorderAxis() {
        #expect(QuickPhraseGridLayout.columnCount(isAccessibilitySize: false) == 2)
        #expect(QuickPhraseGridLayout.columns(isAccessibilitySize: false).count == 2)
        #expect(QuickPhraseGridLayout.reorderAxis(isAccessibilitySize: false) == .horizontal)
        #expect(QuickPhraseGridLayout.indicatorAlignment(axis: .horizontal, side: .before) == .leading)
        #expect(QuickPhraseGridLayout.indicatorAlignment(axis: .horizontal, side: .after) == .trailing)

        let size = CGSize(width: 168, height: 58)
        #expect(QuickPhraseGridLayout.insertionSide(location: CGPoint(x: 30, y: 50), size: size, axis: .horizontal) == .before)
        #expect(QuickPhraseGridLayout.insertionSide(location: CGPoint(x: 130, y: 5), size: size, axis: .horizontal) == .after)

        #expect(QuickPhraseGridLayout.columnCount(isAccessibilitySize: true) == 1)
        #expect(QuickPhraseGridLayout.columns(isAccessibilitySize: true).count == 1)
        #expect(QuickPhraseGridLayout.reorderAxis(isAccessibilitySize: true) == .vertical)
        #expect(QuickPhraseGridLayout.indicatorAlignment(axis: .vertical, side: .before) == .top)
        #expect(QuickPhraseGridLayout.indicatorAlignment(axis: .vertical, side: .after) == .bottom)
        #expect(QuickPhraseGridLayout.insertionSide(location: CGPoint(x: 150, y: 12), size: size, axis: .vertical) == .before)
        #expect(QuickPhraseGridLayout.insertionSide(location: CGPoint(x: 10, y: 46), size: size, axis: .vertical) == .after)

        // Dynamic Type height stays >= 44pt touch target and scales cleanly upward.
        #expect(QuickPhraseGridLayout.resolvedIOSCardHeight(32) == 48)
        #expect(QuickPhraseGridLayout.resolvedIOSCardHeight(58) == 58)
        #expect(QuickPhraseGridLayout.resolvedIOSCardHeight(81.2) == 82)

        // Default iPhone viewport (~351pt scroll area) fits 5 full rows (10 cards);
        // Mac scroll area (280pt maxHeight) fits 4 full rows (8 cards).
        let iosFiveRows = 12 + (5 * QuickPhraseGridLayout.iosBaseCardHeight) + (4 * QuickPhraseGridLayout.gridSpacing)
        let macFourRows = 4 + (4 * QuickPhraseGridLayout.macCardHeight) + (3 * QuickPhraseGridLayout.gridSpacing)
        #expect(iosFiveRows <= 351)
        #expect(macFourRows <= 280)
    }

    @Test("Long-press preview preserves full normal phrases and keeps trailing distinctions on very long similar phrases")
    func contextPreviewPreservesFullAndDistinguishesLongSimilarPhrases() {
        let shortPhrase = "提交修改"
        let mediumPhrase = "把报告整理成飞书文档，放到个人文档库，并在飞书群里同步给所有人 👩‍💻"
        #expect(QuickPhraseGridLayout.contextPreviewText(for: shortPhrase) == shortPhrase)
        #expect(QuickPhraseGridLayout.contextPreviewText(for: mediumPhrase) == mediumPhrase)

        let sharedPrefix = String(repeating: "请按规范检查当前分支代码改动并补充测试验证 ", count: 9)
        let stagingPhrase = sharedPrefix + "最终发布到 staging 泳道并通知研发群 👩‍💻"
        let prodPhrase = sharedPrefix + "最终发布到 production 生产环境并归档报告 🚀"
        #expect(stagingPhrase.count > QuickPhraseGridLayout.previewMaxCharacters)
        #expect(prodPhrase.count > QuickPhraseGridLayout.previewMaxCharacters)

        let stagingPreview = QuickPhraseGridLayout.contextPreviewText(for: stagingPhrase)
        let prodPreview = QuickPhraseGridLayout.contextPreviewText(for: prodPhrase)
        #expect(stagingPreview != prodPreview)
        #expect(stagingPreview.count <= QuickPhraseGridLayout.previewMaxCharacters)
        #expect(prodPreview.count <= QuickPhraseGridLayout.previewMaxCharacters)
        #expect(stagingPreview.contains("…"))
        #expect(prodPreview.contains("…"))
        #expect(stagingPreview.hasPrefix("请按规范检查"))
        #expect(prodPreview.hasPrefix("请按规范检查"))
        #expect(stagingPreview.hasSuffix("staging 泳道并通知研发群 👩‍💻"))
        #expect(prodPreview.hasSuffix("production 生产环境并归档报告 🚀"))
    }
}

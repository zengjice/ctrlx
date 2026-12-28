import SwiftUI
import UniformTypeIdentifiers

package enum QuickPhraseGridLayout {
    package static let standardColumnCount = 2
    package static let accessibilityColumnCount = 1
    package static let cardLineLimit = 2
    package static let gridSpacing: CGFloat = 8
    package static let cardCornerRadius: CGFloat = 12
    package static let iosBaseCardHeight: CGFloat = 58
    package static let iosMinCardHeight: CGFloat = 48
    package static let macCardHeight: CGFloat = 52
    package static let previewLineLimit = 6
    package static let previewMaxCharacters = 180

    package static func columnCount(isAccessibilitySize: Bool) -> Int {
        isAccessibilitySize ? accessibilityColumnCount : standardColumnCount
    }

    package static func columns(isAccessibilitySize: Bool) -> [GridItem] {
        Array(
            repeating: GridItem(.flexible(), spacing: gridSpacing),
            count: columnCount(isAccessibilitySize: isAccessibilitySize)
        )
    }

    package static func reorderAxis(isAccessibilitySize: Bool) -> Axis {
        columnCount(isAccessibilitySize: isAccessibilitySize) == 1 ? .vertical : .horizontal
    }

    package static func resolvedIOSCardHeight(_ scaledHeight: CGFloat) -> CGFloat {
        max(iosMinCardHeight, ceil(scaledHeight))
    }

    package static func indicatorAlignment(axis: Axis, side: InsertionSide) -> Alignment {
        switch (axis, side) {
        case (.horizontal, .before): .leading
        case (.horizontal, .after): .trailing
        case (.vertical, .before): .top
        case (.vertical, .after): .bottom
        }
    }

    package static func insertionSide(location: CGPoint, size: CGSize, axis: Axis) -> InsertionSide {
        let position = axis == .horizontal ? location.x : location.y
        let length = axis == .horizontal ? size.width : size.height
        return InsertionSide(position: position, length: length)
    }

    /// Preserves the full phrase when it fits comfortably in the iOS long-press
    /// preview; for very long phrases, elides the middle so both opening
    /// context and trailing distinguishing details remain visible.
    package static func contextPreviewText(
        for text: String,
        maxCharacters: Int = previewMaxCharacters
    ) -> String {
        let limit = max(3, maxCharacters)
        guard text.count > limit else { return text }
        let budget = limit - 1
        let tailCount = max(1, (budget * 2) / 5)
        let headCount = max(1, budget - tailCount)
        let rawHead = String(text.prefix(headCount))
        let rawTail = String(text.suffix(tailCount))
        let trimmedHead = rawHead.trimmingCharacters(in: .whitespaces)
        let trimmedTail = rawTail.trimmingCharacters(in: .whitespaces)
        let head = trimmedHead.isEmpty ? rawHead : trimmedHead
        let tail = trimmedTail.isEmpty ? rawTail : trimmedTail
        return "\(head)…\(tail)"
    }
}

package struct QuickPhraseDragPayload: Codable, Transferable, Sendable {
    package let id: UUID
    fileprivate static let contentType = UTType(exportedAs: "com.jicezeng.ctrlx.quick-phrase")

    package static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: contentType)
    }
}

@MainActor
private struct QuickPhraseReordering: ViewModifier, DropDelegate {
    let phrase: QuickPhrase
    let store: QuickPhraseStore
    let axis: Axis
    let reportError: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tileSize: CGSize = .zero
    @State private var insertionSide: InsertionSide?

    func body(content: Content) -> some View {
        content
            .draggable(QuickPhraseDragPayload(id: phrase.id)) {
                Text(phrase.text)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(QuickPhraseGridLayout.cardLineLimit)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: 220, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .ctrlxSurface(.card, cornerRadius: QuickPhraseGridLayout.cardCornerRadius)
            }
            .overlay(alignment: overlayAlignment) {
                if insertionSide != nil {
                    DropInsertionIndicator(axis: axis)
                }
            }
            .onGeometryChange(for: CGSize.self, of: \.size) { tileSize = $0 }
            .onChange(of: axis) { insertionSide = nil }
            .onDrop(of: [QuickPhraseDragPayload.contentType], delegate: self)
            .accessibilityAction(named: "Move Earlier") { moveBy(-1) }
            .accessibilityAction(named: "Move Later") { moveBy(1) }
    }

    private var overlayAlignment: Alignment {
        QuickPhraseGridLayout.indicatorAlignment(axis: axis, side: insertionSide ?? .before)
    }

    func dropEntered(info: DropInfo) {
        _ = dropUpdated(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let side = QuickPhraseGridLayout.insertionSide(location: info.location, size: tileSize, axis: axis)
        if insertionSide != side {
            insertionSide = side
        }
        return DropProposal(operation: .copy)
    }

    func dropExited(info: DropInfo) {
        insertionSide = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { insertionSide = nil }
        let type = QuickPhraseDragPayload.contentType
        let providers = info.itemProviders(for: [type])
        guard providers.count == 1, let provider = providers.first else { return false }
        let side = QuickPhraseGridLayout.insertionSide(location: info.location, size: tileSize, axis: axis)
        provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
            guard let data, let item = try? JSONDecoder().decode(QuickPhraseDragPayload.self, from: data) else { return }
            Task { @MainActor in _ = move(item.id, to: phrase.id, side: side) }
        }
        return true
    }

    private func move(_ id: UUID, to target: UUID, side: InsertionSide? = nil) -> Bool {
        do {
            return try withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                try store.move(id, to: target, side: side)
            }
        } catch {
            reportError(error.localizedDescription)
            return false
        }
    }

    private func moveBy(_ offset: Int) {
        guard
            let index = store.phrases.firstIndex(where: { $0.id == phrase.id }),
            store.phrases.indices.contains(index + offset) else { return }
        _ = move(phrase.id, to: store.phrases[index + offset].id)
    }
}

package extension View {
    @MainActor
    func quickPhraseReordering(
        _ phrase: QuickPhrase,
        store: QuickPhraseStore,
        axis: Axis = .horizontal,
        reportError: @escaping (String) -> Void
    ) -> some View {
        modifier(QuickPhraseReordering(phrase: phrase, store: store, axis: axis, reportError: reportError))
    }
}

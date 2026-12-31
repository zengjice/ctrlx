import CtrlxServerCore
import CtrlxCommon
import SwiftUI

/// A prominent section header with icon and title, optionally showing a "+" button with popover and trailing content
struct SectionHeader<Trailing: View, Popover: View>: View {
    let title: String
    let symbol: Symbols
    var isNewRoomDisabled: Bool
    let trailing: Trailing
    let popover: Popover
    let hasPopover: Bool
    let newRoomButtonIdentifier: String?
    var orbieButtonIdentifier: String?
    var orbieButtonHelp: String?
    var onOpenOrbie: (() -> Void)?
    var hasManualRoomOrder = false
    var onRestoreAutomaticOrder: (() -> Void)?
    var isExpanded: Bool?
    var collapsedSummary: String?
    var hasCollapsedAttention = false
    var onToggleExpanded: (() -> Void)?
    @State private var showingPopover = false

    var body: some View {
        HStack(spacing: 6) {
            if let isExpanded, let onToggleExpanded {
                Button(action: onToggleExpanded) {
                    HStack(spacing: 5) {
                        (isExpanded ? Symbols.chevronDown.image : Symbols.chevronRight.image)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10)

                        symbol.image
                            .font(.headline.weight(.semibold))

                        Text(title)
                            .font(.headline.weight(.semibold))
                            .lineLimit(1)

                        if !isExpanded, let collapsedSummary {
                            Text(collapsedSummary)
                                .font(.caption2)
                                .foregroundStyle(hasCollapsedAttention ? Color.orange : .secondary)
                                .lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "Collapse \(title)" : "Expand \(title)")
            } else {
                symbol.image
                    .font(.headline.weight(.semibold))

                Text(title)
                    .font(.headline.weight(.semibold))
                    .lineLimit(1)
            }

            if hasPopover || onOpenOrbie != nil || onRestoreAutomaticOrder != nil || !(trailing is EmptyView) {
                Spacer(minLength: 4)
            }

            if let onRestoreAutomaticOrder {
                Button(action: onRestoreAutomaticOrder) {
                    Symbols.arrowUpArrowDown.image
                        .font(.caption)
                        .foregroundStyle(hasManualRoomOrder ? Color.primary : Color.secondary.opacity(0.5))
                        .frame(width: 24, height: 24)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(!hasManualRoomOrder)
                .accessibilityLabel("Restore Automatic Order")
                .accessibilityIdentifier("restore-automatic-session-order")
                .help(hasManualRoomOrder ? "Restore Automatic Order" : "Already using automatic order")
            }

            if let onOpenOrbie {
                Button(action: onOpenOrbie) {
                    Symbols.sparkles.image
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(orbieButtonHelp ?? "Open Orbie on \(title)")
                .accessibilityIdentifier(orbieButtonIdentifier ?? "")
                .help(orbieButtonHelp ?? "Open Orbie on \(title)")
            }

            if hasPopover {
                Button {
                    showingPopover = true
                } label: {
                    Symbols.plus.image
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(isNewRoomDisabled)
                .accessibilityLabel("Create new room")
                .accessibilityIdentifier(newRoomButtonIdentifier ?? "")
                .macShortcutHelp("Create new room", action: newRoomButtonIdentifier == "new-session-local" ? .newRoom : nil)
                .popover(isPresented: $showingPopover) {
                    popover
                }
            }

            trailing
        }
        .foregroundStyle(.primary)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .padding(.trailing, 8)
    }
}

// Convenience: no popover, no trailing
extension SectionHeader where Trailing == EmptyView, Popover == EmptyView {
    init(title: String, symbol: Symbols) {
        self.title = title
        self.symbol = symbol
        self.isNewRoomDisabled = false
        self.trailing = EmptyView()
        self.popover = EmptyView()
        self.hasPopover = false
        self.newRoomButtonIdentifier = nil
    }
}

// Convenience: popover only, no trailing
extension SectionHeader where Trailing == EmptyView {
    init(
        title: String,
        symbol: Symbols,
        isNewRoomDisabled: Bool = false,
        newRoomButtonIdentifier: String? = nil,
        orbieButtonIdentifier: String? = nil,
        orbieButtonHelp: String? = nil,
        onOpenOrbie: (() -> Void)? = nil,
        hasManualRoomOrder: Bool = false,
        onRestoreAutomaticOrder: (() -> Void)? = nil,
        isExpanded: Bool? = nil,
        collapsedSummary: String? = nil,
        hasCollapsedAttention: Bool = false,
        onToggleExpanded: (() -> Void)? = nil,
        @ViewBuilder popover: () -> Popover
    ) {
        self.title = title
        self.symbol = symbol
        self.isNewRoomDisabled = isNewRoomDisabled
        self.trailing = EmptyView()
        self.popover = popover()
        self.hasPopover = true
        self.newRoomButtonIdentifier = newRoomButtonIdentifier
        self.orbieButtonIdentifier = orbieButtonIdentifier
        self.orbieButtonHelp = orbieButtonHelp
        self.onOpenOrbie = onOpenOrbie
        self.hasManualRoomOrder = hasManualRoomOrder
        self.onRestoreAutomaticOrder = onRestoreAutomaticOrder
        self.isExpanded = isExpanded
        self.collapsedSummary = collapsedSummary
        self.hasCollapsedAttention = hasCollapsedAttention
        self.onToggleExpanded = onToggleExpanded
    }
}

// Convenience: popover + trailing
extension SectionHeader {
    init(
        title: String,
        symbol: Symbols,
        isNewRoomDisabled: Bool = false,
        newRoomButtonIdentifier: String? = nil,
        orbieButtonIdentifier: String? = nil,
        orbieButtonHelp: String? = nil,
        onOpenOrbie: (() -> Void)? = nil,
        hasManualRoomOrder: Bool = false,
        onRestoreAutomaticOrder: (() -> Void)? = nil,
        isExpanded: Bool? = nil,
        collapsedSummary: String? = nil,
        hasCollapsedAttention: Bool = false,
        onToggleExpanded: (() -> Void)? = nil,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder popover: () -> Popover
    ) {
        self.title = title
        self.symbol = symbol
        self.isNewRoomDisabled = isNewRoomDisabled
        self.trailing = trailing()
        self.popover = popover()
        self.hasPopover = true
        self.newRoomButtonIdentifier = newRoomButtonIdentifier
        self.orbieButtonIdentifier = orbieButtonIdentifier
        self.orbieButtonHelp = orbieButtonHelp
        self.onOpenOrbie = onOpenOrbie
        self.hasManualRoomOrder = hasManualRoomOrder
        self.onRestoreAutomaticOrder = onRestoreAutomaticOrder
        self.isExpanded = isExpanded
        self.collapsedSummary = collapsedSummary
        self.hasCollapsedAttention = hasCollapsedAttention
        self.onToggleExpanded = onToggleExpanded
    }
}

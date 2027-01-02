import CtrlxCommon
import CtrlxNetworking
import SwiftUI

@MainActor
struct IOSTabGroupHeader<Content: View>: View {
    @Binding var isExpanded: Bool
    var progress: TerminalProgressState?
    var canUngroup = true
    var onSelect: (() -> Void)?
    var onUngroup: (() -> Void)?
    @ViewBuilder var content: () -> Content

    var body: some View {
        let collapsedProgress = isExpanded ? nil : progress
        HStack(spacing: 0) {
            Button {
                if let onSelect {
                    onSelect()
                } else {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    content()
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .overlay(alignment: .bottom) {
                    if let collapsedProgress {
                        TerminalProgressBar(state: collapsedProgress).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint(onSelect != nil ? "Opens the current or last selected tab in this group." : "")
            .accessibilityIdentifier("tab-group-select")

            Button { isExpanded.toggle() } label: {
                (isExpanded ? Symbols.chevronDown : .chevronRight).image
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: IOSTabRowMetrics.actionWidth, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? "Collapse Tab Group" : "Expand Tab Group")
            .accessibilityValue(collapsedProgress.map { "Collapsed, Terminal progress \($0.accessibilityValueString)" } ?? (isExpanded ? "Expanded" : "Collapsed"))
            .accessibilityIdentifier("tab-group-toggle")

            if let onUngroup {
                Button(action: onUngroup) {
                    Label("Ungroup Tabs", symbol: .xmark)
                        .labelStyle(.iconOnly)
                        .frame(width: IOSTabRowMetrics.actionWidth, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(!canUngroup)
                .accessibilityIdentifier("tab-group-ungroup")
            }
        }
        .frame(minHeight: 44)
        .contentShape(.rect)
    }
}

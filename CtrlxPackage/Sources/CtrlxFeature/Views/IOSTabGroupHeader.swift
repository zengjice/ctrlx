import CtrlxCommon
import CtrlxNetworking
import SwiftUI

@MainActor
struct IOSTabGroupHeader<Content: View>: View {
    @Binding var isExpanded: Bool
    var progress: TerminalProgressState?
    var canUngroup = true
    var onUngroup: (() -> Void)?
    @ViewBuilder var content: () -> Content

    var body: some View {
        let collapsedProgress = isExpanded ? nil : progress
        HStack(spacing: 0) {
            Button { isExpanded.toggle() } label: {
                HStack {
                    (isExpanded ? Symbols.chevronDown : .chevronRight).image
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    content()
                }
                .padding(.trailing, onUngroup == nil ? IOSTabRowMetrics.actionWidth : 0)
                .frame(maxWidth: .infinity, minHeight: 44)
                .overlay(alignment: .bottom) {
                    if let collapsedProgress {
                        TerminalProgressBar(state: collapsedProgress).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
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

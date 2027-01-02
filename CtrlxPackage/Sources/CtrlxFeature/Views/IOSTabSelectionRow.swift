import CtrlxCommon
import CtrlxNetworking
import SwiftUI

enum IOSTabRowMetrics {
    static let indicatorWidth: CGFloat = 32
    static let actionWidth: CGFloat = 44
}

@MainActor
struct IOSTabSelectionRow<Content: View>: View {
    let id: String
    let isSelected: Bool
    let canClose: Bool
    var showsCloseButton = true
    var progress: TerminalProgressState?
    let select: () -> Void
    let close: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 0) {
            Button(action: select) {
                HStack {
                    content()
                    Spacer(minLength: 0)
                    Symbols.checkmark.image
                        .opacity(isSelected ? 1 : 0)
                        .frame(width: IOSTabRowMetrics.indicatorWidth)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .overlay(alignment: .bottom) {
                    if let progress {
                        TerminalProgressBar(state: progress).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityValue(progress.map { "Terminal progress \($0.accessibilityValueString)" } ?? "")
            .accessibilityIdentifier(id)
            if showsCloseButton {
                Button(role: .destructive, action: close) {
                    Label("Close Tab", symbol: .xmark).labelStyle(.iconOnly)
                        .frame(width: IOSTabRowMetrics.actionWidth, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .disabled(!canClose)
                .accessibilityIdentifier("\(id)-close")
            }
        }
    }
}

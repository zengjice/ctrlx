import CtrlxServerCore
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

/// Overlay buttons for splitting a pane horizontally or vertically.
/// Shown on hover in the top-right corner of each pane.
///
/// Shared by local (`WindowPaneLayoutView`) and remote (`RemoteWindowPaneLayoutView`)
/// pane tiles — callers supply the split action, which runs through the local
/// `TmuxService` or through a `ViewerConnection`, respectively.
struct PaneSplitButtons: View {
    let split: (SplitDirection) async -> Void

    @State private var isSplitting = false
    @State private var didPushArrowCursor = false

    var body: some View {
        HStack(spacing: 2) {
            Button {
                runSplit(.horizontal)
            } label: {
                Symbols.rectangleSplit2x1Fill.image
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.ctrlxPressable(pressedScale: 0.92, showsHoverHighlight: true, cornerRadius: 4))
            .help("Split Horizontal")
            .accessibilityLabel("Split Horizontal")

            Button {
                runSplit(.vertical)
            } label: {
                Symbols.rectangleSplit1x2Fill.image
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.ctrlxPressable(pressedScale: 0.92, showsHoverHighlight: true, cornerRadius: 4))
            .help("Split Vertical")
            .accessibilityLabel("Split Vertical")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(3)
        .ctrlxSurface(.floatingPanel, cornerRadius: CtrlxCornerRadius.xs)
        .padding(4)
        .disabled(isSplitting)
        .onHover { hovering in
            if hovering, !didPushArrowCursor {
                NSCursor.arrow.push()
                didPushArrowCursor = true
            } else if !hovering, didPushArrowCursor {
                NSCursor.pop()
                didPushArrowCursor = false
            }
        }
        .onDisappear {
            if didPushArrowCursor {
                NSCursor.pop()
                didPushArrowCursor = false
            }
        }
    }

    private func runSplit(_ direction: SplitDirection) {
        Task {
            isSplitting = true
            defer { isSplitting = false }
            await split(direction)
        }
    }
}

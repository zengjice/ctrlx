import CtrlxServerCore
import CtrlxCommon
import SwiftUI

struct TabReturnToMainButton: View {
    let tab: TabDragPayload
    let name: String
    @Environment(\.workbenchTabContext) private var context

    var body: some View {
        if let context, context.workspaceID != nil, tab.canDetach, let returnToMain = context.returnToMain {
            Button {
                returnToMain(context.drag(tab))
            } label: {
                Symbols.arrowDownRightAndArrowUpLeft.image
                    .font(.caption2.weight(.semibold))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.ctrlxPressable(pressedScale: 0.9, showsHoverHighlight: true, cornerRadius: 4))
            .foregroundStyle(.secondary)
            .help("Return to Main Window")
            .accessibilityLabel("Return tab to main window: \(name)")
        }
    }
}

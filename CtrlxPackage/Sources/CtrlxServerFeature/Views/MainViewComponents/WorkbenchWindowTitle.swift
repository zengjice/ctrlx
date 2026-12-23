import SwiftUI

/// Keep the title compact so the toolbar's empty area retains native window gestures.
struct WorkbenchWindowTitle: ToolbarContent {
    let title: () -> String

    init(title: String) {
        self.title = { title }
    }

    init(title: @escaping () -> String) {
        self.title = title
    }

    var body: some ToolbarContent {
        if #available(macOS 26.1, *) {
            titleItem
                .sharedBackgroundVisibility(.hidden)
                .visibilityPriority(.low)
        } else if #available(macOS 26.0, *) {
            titleItem.sharedBackgroundVisibility(.hidden)
        } else {
            titleItem
        }
        ToolbarItem(id: "ctrlx.toolbar.spacer", placement: .automatic) {
            Spacer()
        }
    }

    private var titleItem: some ToolbarContent {
        ToolbarItem(id: "ctrlx.toolbar.title", placement: .navigation) {
            ObservationScope {
                let text = title()
                Text(text)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 240, alignment: .leading)
                    .help(text)
                    .allowsHitTesting(false)
            }
        }
    }
}

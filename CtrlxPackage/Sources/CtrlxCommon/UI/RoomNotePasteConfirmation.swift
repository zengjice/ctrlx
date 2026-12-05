import CtrlxNetworking
import SwiftUI

@MainActor
public struct RoomNotePasteConfirmation: View {
    let content: RoomNoteContent
    let send: () -> Void
    let cancel: () -> Void

    public init(content: RoomNoteContent, send: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.content = content
        self.send = send
        self.cancel = cancel
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(content.blocks.enumerated()), id: \.offset) { _, block in
                        switch block {
                        case let .text(text): Text(text).frame(maxWidth: .infinity, alignment: .leading)
                        case let .image(image): RoomNoteThumbnail(image: image).frame(maxHeight: 240)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Paste Note")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
                ToolbarItem(placement: .confirmationAction) { Button("Paste", action: send) }
            }
        }
    }
}

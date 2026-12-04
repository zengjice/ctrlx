import SwiftUI

public struct RoomNotesButton: View {
    private let show: (Bool) -> Void

    public init(show: @escaping (Bool) -> Void) {
        self.show = show
    }

    public var body: some View {
        Menu {
            Button { show(true) } label: { Label("New Note", symbol: .plus) }
            Button { show(false) } label: { Label("Show Notes", symbol: .rectangleStack) }
        } label: {
            Label("Notes", symbol: .noteText)
        }
        .accessibilityIdentifier("room-notes-menu")
    }
}

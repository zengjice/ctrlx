import SwiftUI

public struct RoomNotesButton: View {
    private let action: () -> Void

    public init(action: @escaping () -> Void) {
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Label("Show Notes", symbol: .noteText)
        }
        .accessibilityIdentifier("room-notes-open")
    }
}

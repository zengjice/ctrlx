import CtrlxNetworking
import SwiftUI

public struct RoomNotesBadgeIcon: View {
    private let badge: RoomNotesBadge?

    public init(badge: RoomNotesBadge? = nil) {
        self.badge = badge
    }

    public var body: some View {
        ToolbarBadgedSymbol(symbol: .noteText, badge: toolbarBadge(for: badge))
    }

    private func toolbarBadge(for badge: RoomNotesBadge?) -> ToolbarBadgedSymbol.Badge? {
        guard let badge, badge.isVisible else { return nil }
        if let text = badge.labelText {
            return .count(text, tint: badge.hasDueReminder ? .red : .accentColor)
        }
        return .dot(tint: .red)
    }
}

public struct RoomNotesButton: View {
    private let badge: RoomNotesBadge?
    private let action: () -> Void
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone

    public init(badge: RoomNotesBadge? = nil, action: @escaping () -> Void) {
        self.badge = badge
        self.action = action
    }

    private var localCalendar: Calendar {
        var calendar = calendar
        calendar.timeZone = timeZone
        return calendar
    }

    public var body: some View {
        if let badge, badge.earliestReminderDate != nil {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                buttonView(badge: badge.resolved(at: context.date, calendar: localCalendar))
            }
        } else {
            buttonView(badge: badge)
        }
    }

    private func buttonView(badge: RoomNotesBadge?) -> some View {
        Button(action: action) {
            Label {
                Text("Show Notes")
            } icon: {
                RoomNotesBadgeIcon(badge: badge)
            }
        }
        .accessibilityValue(badge?.accessibilitySummary ?? "")
        .accessibilityIdentifier("room-notes-open")
    }
}

public struct NewRoomNoteButton: View {
    private let action: () -> Void

    public init(action: @escaping () -> Void) {
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Label("New Note", symbol: .noteTextBadgePlus)
        }
        .accessibilityIdentifier("agent-notes-new")
    }
}

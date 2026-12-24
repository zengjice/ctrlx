import CtrlxNetworking
import SwiftUI

/// Lightweight toolbar indicator for active and due Room notes.
public struct RoomNotesBadge: Equatable, Sendable {
    public let activeCount: Int
    public let hasDueReminder: Bool
    public let earliestReminderDate: RoomNoteDate?

    public init(
        activeCount: Int = 0,
        hasDueReminder: Bool = false,
        earliestReminderDate: RoomNoteDate? = nil
    ) {
        self.activeCount = max(0, activeCount)
        self.hasDueReminder = hasDueReminder
        self.earliestReminderDate = earliestReminderDate
    }

    public var isVisible: Bool {
        activeCount > 0 || hasDueReminder
    }

    public var labelText: String? {
        guard activeCount > 0 else { return nil }
        return activeCount > 99 ? "99+" : "\(activeCount)"
    }

    public var accessibilitySummary: String {
        if activeCount == 0 {
            return hasDueReminder ? "Reminder due" : ""
        }
        let base = activeCount == 1 ? "1 active note" : "\(activeCount) active notes"
        return hasDueReminder ? "\(base), reminder due" : base
    }

    /// Re-evaluates reminder due status for `now` and `calendar` without issuing any network requests.
    public func resolved(at now: Date, calendar: Calendar = .current) -> Self {
        guard let earliestReminderDate else { return self }
        let due = earliestReminderDate.isDue(at: now, calendar: calendar)
        return .init(activeCount: activeCount, hasDueReminder: due, earliestReminderDate: earliestReminderDate)
    }

    public static func from(
        summaries: [RoomNoteSummary],
        at now: Date = Date(),
        calendar: Calendar = .current
    ) -> Self {
        let active = summaries.filter { !$0.isCompleted }
        let earliest = active.compactMap(\.reminderDate).min()
        let due = earliest?.isDue(at: now, calendar: calendar) ?? false
        return .init(activeCount: active.count, hasDueReminder: due, earliestReminderDate: earliest)
    }

    public static func from(
        notes: [RoomNote],
        at now: Date = Date(),
        calendar: Calendar = .current
    ) -> Self {
        let active = notes.filter { !$0.isCompleted }
        let earliest = active.compactMap(\.reminderDate).min()
        let due = earliest?.isDue(at: now, calendar: calendar) ?? false
        return .init(activeCount: active.count, hasDueReminder: due, earliestReminderDate: earliest)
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
            Label("Show Notes", symbol: .noteText)
        }
        .overlay(alignment: .topTrailing) {
            if let badge, badge.isVisible {
                if let text = badge.labelText {
                    Text(text)
                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(badge.hasDueReminder ? Color.red : Color.accentColor, in: Capsule())
                        .offset(x: 4, y: -4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                } else {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                        .offset(x: 2, y: -2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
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

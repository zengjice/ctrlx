import CtrlxNetworking
import Foundation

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

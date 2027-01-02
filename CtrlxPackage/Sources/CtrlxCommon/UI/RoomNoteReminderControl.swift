import CtrlxNetworking
import SwiftUI

@MainActor
struct RoomNoteReminderControl: View {
    @Binding var date: RoomNoteDate?
    let supported: Bool
    let now: () -> Date
    var controlHeight: CGFloat = 44
    var compactStyle = false
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone

    private var localCalendar: Calendar {
        var calendar = calendar
        calendar.timeZone = timeZone
        return calendar
    }

    var body: some View {
        HStack(spacing: compactStyle ? 4 : 8) {
            if date == nil {
                Button { date = RoomNoteDate(now(), calendar: localCalendar) } label: {
                    Label("Remind on", symbol: .calendar)
                        .font(.callout)
                        .frame(minHeight: controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(!supported)
                .help(supported ? "Change the card color on this date. No notifications." : "Update the Host Mac to set note reminder dates.")
                .accessibilityLabel("Remind on")
                .accessibilityIdentifier("agent-note-reminder-add")
            } else if compactStyle {
                Symbols.calendar.image
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } else {
                Label("Remind on", symbol: .calendar).font(.callout).foregroundStyle(.secondary)
            }
            if !compactStyle {
                Spacer()
            }
            if date != nil {
                DatePicker("Reminder date", selection: Binding(get: {
                    date?.date(in: localCalendar) ?? now()
                }, set: {
                    date = RoomNoteDate($0, calendar: localCalendar)
                }), displayedComponents: .date)
                    .datePickerStyle(.compact).labelsHidden()
                    .fixedSize()
                    .disabled(!supported)
                    .accessibilityIdentifier("agent-note-reminder-date")
                Button { date = nil } label: {
                    Symbols.xmarkCircleFill.image.frame(minWidth: controlHeight, minHeight: controlHeight)
                }
                .buttonStyle(.borderless)
                .help("Remove reminder date").accessibilityLabel("Remove Reminder Date")
                .accessibilityIdentifier("agent-note-reminder-clear")
            }
        }
        .frame(minHeight: controlHeight)
    }
}

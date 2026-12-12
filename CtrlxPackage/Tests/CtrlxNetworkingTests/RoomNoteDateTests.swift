import Foundation
import Testing
@testable import CtrlxNetworking

struct RoomNoteDateTests {
    private func calendar(offset: Int = 0) throws -> Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = try #require(TimeZone(secondsFromGMT: offset))
        return result
    }

    @Test("Calendar dates validate leap years and reject malformed saved values")
    func validation() throws {
        let leapDay = try #require(RoomNoteDate(year: 2_024, month: 2, day: 29))
        #expect(leapDay.description == "2024-02-29")
        #expect(try JSONDecoder().decode(RoomNoteDate.self, from: JSONEncoder().encode(leapDay)) == leapDay)
        for (year, month, day) in [(0, 1, 1), (10_000, 1, 1), (2_026, 13, 1), (2_026, 2, 29), (2_026, 4, 31), (2_026, 1, 0)] {
            #expect(RoomNoteDate(year: year, month: month, day: day) == nil)
            let data = try JSONSerialization.data(withJSONObject: ["year": year, "month": month, "day": day])
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(RoomNoteDate.self, from: data) }
        }
    }

    @Test("Date-picker conversions keep the selected day across time zones and calendar preferences", arguments: [-28_800, 0, 28_800, 50_400])
    func pickerRoundTrip(offset: Int) throws {
        let selected = try #require(RoomNoteDate(year: 2_024, month: 2, day: 29))
        let local = try calendar(offset: offset)
        let instant = try #require(selected.date(in: local))
        #expect(RoomNoteDate(instant, calendar: local) == selected)
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = local.timeZone
        #expect(RoomNoteDate(instant, calendar: buddhist) == selected)
    }

    @Test("Reminders begin on the local calendar day and stay due until completed")
    func dueDayAndCompletion() throws {
        let utc = try calendar()
        let day = try #require(RoomNoteDate(year: 2_026, month: 12, day: 12))
        let justBeforeUTC = try #require(utc.date(from: DateComponents(year: 2_026, month: 12, day: 11, hour: 23, minute: 59)))
        #expect(!day.isDue(at: justBeforeUTC, calendar: utc))
        #expect(try day.isDue(at: justBeforeUTC, calendar: calendar(offset: 28_800)))
        let midnight = justBeforeUTC.addingTimeInterval(60)
        var note = RoomNote(id: UUID(), text: "A reminder", createdAt: midnight, updatedAt: midnight, reminderDate: day)
        let contentID = note.content.contentID
        #expect(note.isReminderDue(at: midnight, calendar: utc))
        #expect(RoomNoteSummary(note).isReminderDue(at: midnight.addingTimeInterval(86_400), calendar: utc))
        note.pendingAcceptanceAt = midnight
        #expect(note.isReminderDue(at: midnight, calendar: utc))
        note.completedAt = midnight
        #expect(!note.isReminderDue(at: midnight, calendar: utc))
        #expect(!RoomNoteSummary(note).isReminderDue(at: midnight, calendar: utc))
        note.completedAt = nil
        #expect(note.isReminderDue(at: midnight, calendar: utc))
        note.reminderDate = nil
        #expect(!note.isReminderDue(at: midnight, calendar: utc))
        #expect(note.content.contentID == contentID)
    }

    @Test("Reminder metadata survives wire/catalog/incremental reads and is optional for old notes")
    func wireCompatibility() throws {
        let date = try #require(RoomNoteDate(year: 2_026, month: 12, day: 12))
        let note = RoomNote(id: UUID(), text: "Keep this content", createdAt: .now, updatedAt: .now, reminderDate: date)
        let decoded = try #require(RoomNotesWire.decode(RoomNotesWire.encode([note])).first)
        #expect(decoded.reminderDate == date)
        let summary = try JSONDecoder().decode(RoomNoteSummary.self, from: JSONEncoder().encode(RoomNoteSummary(note)))
        #expect(summary.restoring(note.content).reminderDate == date)
        let change = RoomNoteChange(note: note, knownContentID: note.content.contentID)
        #expect(try change.restoringContent(from: note).reminderDate == date)
        let roomID = UUID()
        let command = ManageRoomNotes(roomID: roomID, operation: .setReminderDate(id: note.id, date: date, expectedDate: nil)).commandType
        #expect(command.usesFileRequestQueue)
        #expect(try JSONDecoder().decode(CommandType.self, from: JSONEncoder().encode(command)) == command)
        let clear = ManageRoomNotes(roomID: UUID(), operation: .setReminderDate(id: note.id, date: nil, expectedDate: date)).commandType
        #expect(try JSONDecoder().decode(CommandType.self, from: JSONEncoder().encode(clear)) == clear)
        #expect(command.diagnosticDescription == "manageRoomNotes.setReminderDate roomID=\(roomID)")
        var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(note)) as? [String: Any])
        old.removeValue(forKey: "reminderDate")
        #expect(try JSONDecoder().decode(RoomNote.self, from: JSONSerialization.data(withJSONObject: old)).reminderDate == nil)
    }
}

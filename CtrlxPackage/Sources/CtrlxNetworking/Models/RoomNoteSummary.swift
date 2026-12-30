import Foundation

/// Read-only list metadata. Full image bodies are fetched only when editing or copying.
public struct RoomNoteSummary: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let preview: String
    public let createdAt: Date
    public let updatedAt: Date
    public let completedAt: Date?
    public let pendingAcceptanceAt: Date?
    public let reminderDate: RoomNoteDate?
    public let pinnedAt: Date?
    public let contentID: String
    public let imageID: String?

    public init(_ note: RoomNote) {
        let identity = note.content.summaryIdentity()
        self.init(note, contentID: identity.contentID, imageID: identity.imageID)
    }

    public init(_ note: RoomNote, contentID: String, imageID: String?) {
        self.id = note.id
        self.preview = note.preview
        self.createdAt = note.createdAt
        self.updatedAt = note.updatedAt
        self.completedAt = note.completedAt
        self.pendingAcceptanceAt = note.pendingAcceptanceAt
        self.reminderDate = note.reminderDate
        self.pinnedAt = note.pinnedAt
        self.contentID = contentID
        self.imageID = imageID
    }

    public var isCompleted: Bool {
        completedAt != nil
    }

    public var isPinned: Bool {
        !isCompleted && pinnedAt != nil
    }

    public var status: RoomNoteStatus {
        isCompleted ? .done : pendingAcceptanceAt == nil ? .active : .pendingAcceptance
    }

    public func isReminderDue(at now: Date, calendar: Calendar = .current) -> Bool {
        !isCompleted && reminderDate?.isDue(at: now, calendar: calendar) == true
    }

    public func restoring(_ content: RoomNoteContent) -> RoomNote {
        let text = content.plainText
        return .init(
            id: id,
            text: text,
            createdAt: createdAt,
            updatedAt: updatedAt,
            richContent: content == RoomNoteContent(text: text) ? nil : content,
            completedAt: completedAt,
            pendingAcceptanceAt: pendingAcceptanceAt,
            reminderDate: reminderDate,
            pinnedAt: pinnedAt
        )
    }
}

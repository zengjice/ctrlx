import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import Darwin
import Dependencies
import DependenciesMacros
import Foundation
import ImageIO
import UniformTypeIdentifiers

@DependencyClient
package struct CLIFileReader: Sendable {
    package var read: @Sendable (_ path: String, _ maximumBytes: Int) async throws -> Data
}

extension CLIFileReader: DependencyKey {
    package static let liveValue = Self(read: { path, limit in
        try await Task.detached {
            guard path.hasPrefix("/") else { throw RoomNotesWire.Failure("Use an absolute file path.") }
            let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw RoomNotesWire.Failure("Choose a regular file.")
            }
            var data = Data()
            while let part = try file.read(upToCount: min(64 * 1_024, limit + 1 - data.count)), !part.isEmpty {
                data.append(part)
                guard data.count <= limit else { throw RoomNotesWire.Failure("The file exceeds the command's size limit.") }
            }
            return data
        }.value
    })
}

@MainActor
final package class RoomNotesCLIService {
    package nonisolated static let methods = ["notes.rooms", "notes.list", "notes.get", "notes.create", "notes.update", "notes.patch", "notes.thumbnail", "notes.setStatus", "notes.setReminderDate", "notes.delete"]
    private let store: AgentNotesStore
    private let rooms: () -> [ResourceRoom]
    private let roomForPane: (String) -> UUID?
    @Dependency(CLIFileReader.self) private var files
    @Dependency(\.date.now) private var now

    package init(store: AgentNotesStore, rooms: @escaping () -> [ResourceRoom], roomForPane: @escaping (String) -> UUID?) {
        self.store = store
        self.rooms = rooms
        self.roomForPane = roomForPane
    }

    package func handle(_ request: JSONRPCRequest) async -> JSONRPCResponse {
        do {
            let result = try await perform(request)
            return .init(id: request.id, result: result)
        } catch {
            return .init(id: request.id, error: .init(code: "notes_failed", message: error.localizedDescription))
        }
    }

    private func perform(_ request: JSONRPCRequest) async throws -> [String: JSONValue] {
        guard Self.methods.contains(request.method) else { throw RoomNotesWire.Failure("Unknown notes command.") }
        let p = request.params
        let common: Set = ["room", "pane_id"]
        let content: Set = ["text", "text_file", "content_file", "images"]
        let allowed: Set<String>
        switch request.method {
        case "notes.rooms": allowed = []
        case "notes.list": allowed = common.union(["status", "limit", "offset", "due"])
        case "notes.get": allowed = common.union(["id"])
        case "notes.create": allowed = common.union(content).union(["id"])
        case "notes.update": allowed = common.union(content).union(["id", "revision"])
        case "notes.patch": allowed = common.union(["id", "revision", "patch_file", "patch"])
        case "notes.thumbnail": allowed = common.union(["id", "image_id", "index"])
        case "notes.setStatus": allowed = common.union(["id", "revision", "status"])
        case "notes.setReminderDate": allowed = common.union(["id", "revision", "date"])
        default: allowed = common.union(["id", "revision"])
        }
        guard Set(p.keys).isSubset(of: allowed) else { throw RoomNotesWire.Failure("Unsupported notes parameters.") }
        if request.method == "notes.rooms" {
            return ["rooms": .array(rooms().map { .object(["id": .string($0.id.uuidString), "name": .string($0.name)]) })]
        }
        if let issue = store.issue {
            throw RoomNotesWire.Failure(issue)
        }
        // Pin the target Room UUID before any suspension (including initial async archive load)
        // so a renamed Room or moved pane cannot retarget an in-flight request (R14).
        let room = try resolve(p)
        let scope = RoomNoteScope(hostID: nil, roomID: room.id)
        let storeAvailable = store.availability(for: scope)
        let isAvailable: @MainActor () -> Bool = { [rooms] in
            rooms().contains(where: { $0.id == room.id }) && storeAvailable()
        }
        await store.ensureLoaded()
        if let issue = store.issue {
            throw RoomNotesWire.Failure(issue)
        }
        guard isAvailable() else {
            throw RoomNotesWire.Failure("This Room was closed.")
        }
        let revision = store.revision
        let existing = store.notes(for: scope)
        if request.method == "notes.list" {
            let limit = try integer(p, "limit", default: 50), offset = try integer(p, "offset", default: 0)
            guard (1...100).contains(limit), offset >= 0 else { throw RoomNotesWire.Failure("Use limit 1...100 and a nonnegative offset.") }
            let status = try string(p, "status")
            guard status == nil || RoomNoteStatus(rawValue: status ?? "") != nil else { throw RoomNotesWire.Failure("Unknown note status.") }
            guard p["due"] == nil || p["due"]?.boolValue != nil else { throw RoomNotesWire.Failure("Expected a boolean for due.") }
            let timestamp = now
            let filtered = existing.filter { (status == nil || $0.status.rawValue == status) && (p["due"]?.boolValue != true || $0.isReminderDue(at: timestamp)) }
            let page = filtered.dropFirst(min(offset, filtered.count)).prefix(limit)
            return ["room_id": .string(room.id.uuidString), "revision": .string(revision.uuidString), "notes": .array(page.map { .object(Self.summary($0, now: timestamp)) }), "total": .int(filtered.count), "next_offset": offset + page.count < filtered.count ? .int(offset + page.count) : .null]
        }
        let id = try uuid(p, "id")
        let note = existing.first { $0.id == id }
        if request.method == "notes.get" {
            guard let note else { throw RoomNotesWire.Failure("This note does not exist in the selected Room.") }
            let timestamp = now
            return try await Task.detached {
                var value = Self.summary(note, now: timestamp)
                value["text"] = .string(note.text)
                value["content"] = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(note.content))
                return ["room_id": .string(room.id.uuidString), "revision": .string(revision.uuidString), "note": .object(value)]
            }.value
        }
        if request.method == "notes.thumbnail" {
            guard let note else { throw RoomNotesWire.Failure("This note does not exist in the selected Room.") }
            let targetImage = try Self.selectNoteImage(from: note, params: p)
            let preview = await targetImage.makePreview() ?? targetImage
            return [
                "room_id": .string(room.id.uuidString),
                "id": .string(id.uuidString),
                "image_id": .string(targetImage.contentID),
                "format": .string(preview.format.rawValue),
                "data_base64": .string(preview.data.base64EncodedString()),
            ]
        }
        let expected = request.method == "notes.create" ? nil : try uuid(p, "revision")
        let operation: ManageRoomNotes.Operation
        switch request.method {
        case "notes.create",
             "notes.update":
            let content = try await loadContent(p)
            if request.method == "notes.update", note == nil {
                throw RoomNotesWire.Failure("This note was deleted. Refresh Notes before editing.")
            }
            if request.method == "notes.update", note?.richContent != nil, p["content_file"] == nil {
                throw RoomNotesWire.Failure("This note contains images. Export it and use --content-file to preserve its ordered content.")
            }
            operation = .saveContent(id: id, content: content, expectedContent: request.method == "notes.create" ? nil : note?.content)
        case "notes.patch":
            guard let note else {
                throw RoomNotesWire.Failure("This note was deleted. Refresh Notes before editing.")
            }
            let patch: RoomNoteContentPatch
            if let patchFile = try string(p, "patch_file") {
                let data = try await files.read(patchFile, 16 * 1_024 * 1_024)
                patch = try await Task.detached { try JSONDecoder().decode(RoomNoteContentPatch.self, from: data) }.value
            } else if let rawPatch = p["patch"] {
                patch = try rawPatch.decode(RoomNoteContentPatch.self)
            } else {
                throw RoomNotesWire.Failure("Expected patch_file or patch JSON object.")
            }
            operation = .savePatch(id: id, patch: patch, expectedContentID: note.content.contentID)
        case "notes.setStatus":
            guard let name = try string(p, "status"), let status = RoomNoteStatus(rawValue: name) else { throw RoomNotesWire.Failure("Choose active, pendingAcceptance or done.") }
            operation = .setStatus(id: id, status: status)
        case "notes.setReminderDate":
            guard let note else { throw RoomNotesWire.Failure("This note was deleted. Refresh Notes before editing.") }
            let date: RoomNoteDate?
            if p["date"] == .null {
                date = nil
            } else {
                guard let raw = try string(p, "date"), let parsed = Self.parseDate(raw) else { throw RoomNotesWire.Failure("Expected a valid YYYY-MM-DD date, or null to clear it.") }
                date = parsed
            }
            operation = .setReminderDate(id: id, date: date, expectedDate: note.reminderDate)
        default: operation = .delete(id: id)
        }
        guard isAvailable() else { throw RoomNotesWire.Failure("This Room was closed.") }
        guard expected == nil || expected == store.revision else { throw RoomNotesWire.Failure("Notes changed. Refresh the list or note and retry with its revision.") }
        _ = try await store.applyAsync(
            operation,
            for: scope,
            expectedRevision: expected,
            isAvailable: isAvailable
        )
        return ["room_id": .string(room.id.uuidString), "id": .string(id.uuidString), "revision": .string(store.revision.uuidString)]
    }

    private func resolve(_ p: [String: JSONValue]) throws -> ResourceRoom {
        let name = try string(p, "room"), pane = try string(p, "pane_id")
        guard name == nil || pane == nil else { throw RoomNotesWire.Failure("Choose one Room or pane target.") }
        let matches: [ResourceRoom]
        if let name {
            matches = rooms().filter { $0.name == name || $0.id == UUID(uuidString: name) }
        } else if let pane, let id = roomForPane(pane) {
            matches = rooms().filter { $0.id == id }
        } else {
            throw RoomNotesWire.Failure("Use --room or run inside a known terminal. List targets with notes rooms.")
        }
        guard matches.count == 1, let room = matches.first else { throw RoomNotesWire.Failure("The Room is unavailable or ambiguous. Refresh notes rooms.") }
        return room
    }

    private func loadContent(_ p: [String: JSONValue]) async throws -> RoomNoteContent {
        try await Self.loadContent(p, readFile: { path, limit in
            try await self.files.read(path, limit)
        })
    }

    package static func loadContent(
        _ p: [String: JSONValue],
        readFile: (String, Int) async throws -> Data
    ) async throws -> RoomNoteContent {
        let text = try Self.stringParam(p, "text")
        let textFile = try Self.stringParam(p, "text_file")
        let contentFile = try Self.stringParam(p, "content_file")
        let images: [String]
        if let raw = p["images"] {
            guard case let .array(values) = raw, values.allSatisfy({ $0.stringValue != nil }), values.count <= 16 else { throw RoomNotesWire.Failure("Use at most 16 image paths.") }
            images = values.compactMap(\.stringValue)
        } else {
            images = []
        }
        guard
            [text != nil, textFile != nil, contentFile != nil].filter({ $0 }).count <= 1,
            contentFile == nil || images.isEmpty else { throw RoomNotesWire.Failure("Choose one text source or --content-file.") }
        if let contentFile {
            let data = try await readFile(contentFile, 16 * 1_024 * 1_024)
            return try await Task.detached {
                let content = try JSONDecoder().decode(RoomNoteContent.self, from: data)
                try content.validate()
                for image in content.images {
                    guard try Self.image(image.data).format == image.format else { throw RoomNotesWire.Failure("An image's format does not match its data.") }
                }
                return content
            }.value
        }
        var value = text ?? ""
        guard value.utf8.count <= 64 * 1_024 else { throw RoomNotesWire.Failure("Use a text file for notes larger than 64 KiB.") }
        if let textFile {
            let data = try await readFile(textFile, 16 * 1_024 * 1_024)
            guard let decoded = String(data: data, encoding: .utf8) else { throw RoomNotesWire.Failure("The text file must be UTF-8.") }
            value = decoded
        }
        var blocks: [RoomNoteContent.Block] = value.isEmpty ? [] : [.text(value)]
        var minimumBytes = value.utf8.count
        for path in images {
            let data = try await readFile(path, RoomNoteImage.maximumBytes)
            minimumBytes += (data.count + 2) / 3 * 4
            guard minimumBytes <= 16 * 1_024 * 1_024 else { throw RoomNotesWire.Failure("The note exceeds 16 MiB. Keep its images in separate notes.") }
            let image = try await Task.detached { try Self.image(data) }.value
            blocks.append(.image(image))
        }
        let content = RoomNoteContent(blocks: blocks)
        try await Task.detached { try content.validate() }.value
        return content
    }

    package nonisolated static func selectNoteImage(from note: RoomNote, params p: [String: JSONValue]) throws -> RoomNoteImage {
        let images = note.content.images
        let hasImageID = p["image_id"] != nil && p["image_id"] != .null
        let hasIndex = p["index"] != nil && p["index"] != .null
        if hasImageID && hasIndex {
            throw RoomNotesWire.Failure("Specify either image_id or index, not both.")
        }
        if hasImageID {
            let raw = try stringParam(p, "image_id") ?? ""
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard normalized.count == 64, normalized.allSatisfy(\.isHexDigit) else {
                throw RoomNotesWire.Failure("image_id must be a 64-character hex contentID.")
            }
            guard let found = images.first(where: { $0.contentID == normalized }) else {
                throw RoomNotesWire.Failure("Requested note image '\(normalized)' was not found.")
            }
            return found
        }
        let idx = try intParam(p, "index", default: 0)
        guard idx >= 0, idx < images.count else {
            throw RoomNotesWire.Failure("Image index \(idx) is out of bounds (note has \(images.count) image(s)).")
        }
        return images[idx]
    }

    private nonisolated static func image(_ data: Data) throws -> RoomNoteImage {
        guard
            let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
            let type = CGImageSourceGetType(source), [UTType.png.identifier, UTType.jpeg.identifier].contains(type as String) else { throw RoomNotesWire.Failure("Choose a readable PNG or JPEG image.") }
        return RoomNoteImage(data: data, format: type as String == UTType.png.identifier ? .png : .jpeg)
    }

    package nonisolated static func summary(_ note: RoomNote, now: Date) -> [String: JSONValue] {
        ["id": .string(note.id.uuidString), "text": .string(String(note.text.prefix(180))), "status": .string(note.status.rawValue), "image_count": .int(note.content.images.count), "reminder_date": note.reminderDate.map { .string($0.description) } ?? .null, "is_due": .bool(note.isReminderDue(at: now)), "created_at": .string(ISO8601DateFormatter().string(from: note.createdAt)), "updated_at": .string(ISO8601DateFormatter().string(from: note.updatedAt))]
    }

    package nonisolated static func parseDate(_ raw: String) -> RoomNoteDate? {
        let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
        guard
            parts.map(\.count) == [4, 2, 2], parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
            let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else { return nil }
        return RoomNoteDate(year: year, month: month, day: day)
    }

    private nonisolated static func stringParam(_ p: [String: JSONValue], _ key: String) throws -> String? {
        guard let value = p[key] else { return nil }
        guard case let .string(text) = value else { throw RoomNotesWire.Failure("Expected a string for \(key).") }
        return text
    }

    private nonisolated static func intParam(_ p: [String: JSONValue], _ key: String, default fallback: Int) throws -> Int {
        guard let value = p[key] else { return fallback }
        guard case let .int(number) = value else { throw RoomNotesWire.Failure("Expected an integer for \(key).") }
        return number
    }

    private func string(_ p: [String: JSONValue], _ key: String) throws -> String? {
        guard let value = p[key] else { return nil }
        guard case let .string(text) = value else { throw RoomNotesWire.Failure("Expected a string for \(key).") }
        return text
    }

    private func uuid(_ p: [String: JSONValue], _ key: String) throws -> UUID {
        guard let text = try string(p, key), let id = UUID(uuidString: text) else { throw RoomNotesWire.Failure("Expected a UUID for \(key).") }
        return id
    }

    private func integer(_ p: [String: JSONValue], _ key: String, default fallback: Int) throws -> Int {
        guard let value = p[key] else { return fallback }
        guard case let .int(number) = value else { throw RoomNotesWire.Failure("Expected an integer for \(key).") }
        return number
    }
}

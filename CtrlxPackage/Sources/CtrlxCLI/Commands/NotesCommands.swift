import ArgumentParser
import Foundation

struct NotesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "notes", abstract: "Manage Host-backed Room notes", subcommands: [NotesRoomsCommand.self, NotesListCommand.self, NotesShowCommand.self, NotesExportCommand.self, NotesCreateCommand.self, NotesUpdateCommand.self, NotesPatchCommand.self, NotesThumbnailCommand.self, NotesStatusCommand.self, NotesReminderCommand.self, NotesDeleteCommand.self], aliases: ["note"])
}

protocol LocalRPCCommand: ParsableCommand {
    var options: GlobalOptions { get }
    var method: String { get }
    var timeout: TimeInterval { get }
    var requiredMethods: [String] { get }
    func parameters() throws -> [String: JSONValue]
}

extension LocalRPCCommand {
    var requiredMethods: [String] {
        [method]
    }

    var timeout: TimeInterval {
        30
    }

    func run() throws {
        let response = try executeLocalRequest(method: method, params: parameters(), options: options, timeout: timeout, requiredMethods: requiredMethods)
        printResponse(response, json: options.json, method: method)
    }
}

func executeLocalRequest(method: String, params: [String: JSONValue], options: GlobalOptions, timeout: TimeInterval = 30, responseLimit: Int = 512 * 1_024, requiredMethods: [String]? = nil) throws -> JSONRPCResponse {
    let started = ProcessInfo.processInfo.systemUptime
    let capabilities = try executeRequest(method: "system.capabilities", options: options, timeoutSeconds: min(10, timeout), responseLimit: 128 * 1_024)
    guard case let .array(methods) = capabilities.result?["methods"], (requiredMethods ?? [method]).allSatisfy({ methods.contains(.string($0)) }) else {
        let message = "Update the CtrlX app owning this socket to use \(method)."
        if options.json {
            printResponse(.init(id: UUID().uuidString, error: .init(code: "unsupported_method", message: message)), json: true)
            throw ExitCode.failure
        }
        throw ValidationError(message)
    }
    let remaining = timeout - (ProcessInfo.processInfo.systemUptime - started)
    guard remaining > 0 else { throw CLIError.responseTimeout }
    return try executeRequest(method: method, params: params, options: options, timeoutSeconds: remaining, responseLimit: responseLimit)
}

func notesTarget(_ options: GlobalOptions) throws -> [String: JSONValue] {
    guard options.window == nil, options.room == nil || options.pane == nil else { throw ValidationError("Choose --room or --pane; --window is not a notes target.") }
    if let room = options.room, !room.isEmpty {
        return ["room": .string(room)]
    }
    guard let pane = options.pane ?? options.callingPaneId, !pane.isEmpty else { throw ValidationError("Choose --room from notes rooms, or run inside a CtrlX terminal.") }
    return ["pane_id": .string(pane)]
}

func notesUUID(_ value: String) throws -> String {
    guard let id = UUID(uuidString: value) else { throw ValidationError("Expected a note or revision UUID from notes list/show.") }
    return id.uuidString
}

func notesContentID(_ value: String) throws -> String {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard trimmed.count == 64, trimmed.allSatisfy(\.isHexDigit) else {
        throw ValidationError("Expected a 64-character hex image contentID (or omit --image-id and use --index <N>).")
    }
    return trimmed
}

func localCLIPath(_ value: String) -> String {
    URL(fileURLWithPath: (value as NSString).expandingTildeInPath).standardizedFileURL.path
}

struct NotesRoomsCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "rooms", abstract: "List persistent Room IDs and names, including resource-only Rooms")
    @OptionGroup var options: GlobalOptions
    var method: String {
        "notes.rooms"
    }

    func parameters() throws -> [String: JSONValue] {
        [:]
    }
}

struct NotesListCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List note previews and statuses without image data")
    @Option var status: String?
    @Option var limit = 50
    @Option var offset = 0
    @Flag(help: "Only unfinished notes due today or earlier, using the Host calendar") var due = false
    @OptionGroup var options: GlobalOptions
    var method: String {
        "notes.list"
    }

    var requiredMethods: [String] {
        due ? [method, "notes.setReminderDate"] : [method]
    }

    func parameters() throws -> [String: JSONValue] {
        guard (1...100).contains(limit), offset >= 0 else { throw ValidationError("Use --limit 1...100 and a nonnegative --offset.") }
        var result = try notesTarget(options)
        result["limit"] = .int(limit)
        result["offset"] = .int(offset)
        if due {
            result["due"] = .bool(true)
        }
        if let status, status != "all" {
            result["status"] = try .string(noteStatus(status))
        }
        return result
    }
}

struct NoteIDOptions: ParsableArguments {
    @Argument(help: "Note UUID from notes list") var id: String
    func parameters(_ options: GlobalOptions) throws -> [String: JSONValue] {
        try notesTarget(options).merging(["id": .string(notesUUID(id))]) { _, new in new }
    }
}

struct NotesShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Read one note; --json includes ordered text/image content", aliases: ["get"])
    @OptionGroup var note: NoteIDOptions
    @OptionGroup var options: GlobalOptions
    func run() throws {
        let response = try executeLocalRequest(method: "notes.get", params: note.parameters(options), options: options, responseLimit: 48 * 1_024 * 1_024)
        if options.json {
            printResponse(response, json: true)
        } else if case let .object(note) = response.result?["note"], let text = note["text"]?.stringValue {
            print(text)
        }
    }
}

struct NotesExportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "export", abstract: "Export ordered note content as JSON for --content-file, preserving images")
    @OptionGroup var note: NoteIDOptions
    @Option(help: "Local output JSON file") var output: String
    @OptionGroup var options: GlobalOptions
    func run() throws {
        let response = try executeLocalRequest(method: "notes.get", params: note.parameters(options), options: options, responseLimit: 48 * 1_024 * 1_024)
        guard case let .object(note) = response.result?["note"], let content = note["content"] else { throw ValidationError("The Host did not return note content.") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let path = localCLIPath(output)
        try encoder.encode(content).write(to: URL(fileURLWithPath: path), options: .atomic)
        printResponse(.init(id: response.id, result: ["path": .string(path)]), json: options.json)
    }
}

struct NoteContentOptions: ParsableArguments {
    @Option var text: String?
    @Option(help: "UTF-8 text file on this Host, at most 16 MiB") var textFile: String?
    @Option(help: "Content JSON from notes export, at most 16 MiB") var contentFile: String?
    @Option(name: .customLong("image"), help: "PNG/JPEG path on this Host, at most 8 MiB; repeat to add images") var images: [String] = []
    func parameters() throws -> [String: JSONValue] {
        guard
            [text != nil, textFile != nil, contentFile != nil].filter({ $0 }).count <= 1,
            contentFile == nil || images.isEmpty, images.count <= 16,
            text != nil || textFile != nil || contentFile != nil || !images.isEmpty else { throw ValidationError("Provide --text, --text-file and/or --image, or --content-file.") }
        var result: [String: JSONValue] = [:]
        if let text {
            guard text.utf8.count <= 64 * 1_024 else { throw ValidationError("Use --text-file for text larger than 64 KiB.") }
            result["text"] = .string(text)
        }
        if let textFile {
            result["text_file"] = .string(localCLIPath(textFile))
        }
        if let contentFile {
            result["content_file"] = .string(localCLIPath(contentFile))
        }
        if !images.isEmpty {
            result["images"] = .array(images.map { .string(localCLIPath($0)) })
        }
        return result
    }
}

struct NotesCreateCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "add", abstract: "Create a Room note; reuse --id to retry safely", aliases: ["create"])
    @Option var id: String?
    @OptionGroup var content: NoteContentOptions
    @OptionGroup var options: GlobalOptions
    var method: String {
        "notes.create"
    }

    func parameters() throws -> [String: JSONValue] {
        var p = try notesTarget(options).merging(content.parameters()) { _, new in new }
        p["id"] = try .string(notesUUID(id ?? UUID().uuidString))
        return p
    }
}

struct NotesUpdateCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "update", abstract: "Update a note with its current revision; use --content-file for image notes")
    @OptionGroup var note: NoteIDOptions
    @Option var revision: String
    @OptionGroup var content: NoteContentOptions
    @OptionGroup var options: GlobalOptions
    var method: String {
        "notes.update"
    }

    func parameters() throws -> [String: JSONValue] {
        var p = try note.parameters(options).merging(content.parameters()) { _, new in new }
        p["revision"] = try .string(notesUUID(revision))
        return p
    }
}

func noteStatus(_ value: String) throws -> String {
    switch value {
    case "active",
         "done": value
    case "pending",
         "pending-acceptance",
         "pendingAcceptance": "pendingAcceptance"
    default: throw ValidationError("Choose active, pending or done.")
    }
}

struct NotesStatusCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Set active, pending or done without changing the note's content")
    @OptionGroup var note: NoteIDOptions
    @Argument var status: String
    @Option var revision: String
    @OptionGroup var options: GlobalOptions
    var method: String {
        "notes.setStatus"
    }

    func parameters() throws -> [String: JSONValue] {
        try note.parameters(options).merging(["status": .string(noteStatus(status)), "revision": .string(notesUUID(revision))]) { _, new in new }
    }
}

struct NotesReminderCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "reminder", abstract: "Set a note's calendar date (YYYY-MM-DD), or clear it, without changing its content")
    @OptionGroup var note: NoteIDOptions
    @Argument(help: "YYYY-MM-DD or clear") var date: String
    @Option var revision: String
    @OptionGroup var options: GlobalOptions
    var method: String {
        "notes.setReminderDate"
    }

    func parameters() throws -> [String: JSONValue] {
        let value: JSONValue
        if date == "clear" {
            value = .null
        } else {
            let parts = date.split(separator: "-", omittingEmptySubsequences: false)
            guard
                parts.map(\.count) == [4, 2, 2], parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
                let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]), year > 0 else { throw ValidationError("Use a valid YYYY-MM-DD calendar date or clear.") }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            guard let instant = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { throw ValidationError("Use a valid YYYY-MM-DD calendar date or clear.") }
            let components = calendar.dateComponents([.year, .month, .day], from: instant)
            guard components.year == year, components.month == month, components.day == day else { throw ValidationError("Use a valid YYYY-MM-DD calendar date or clear.") }
            value = .string(date)
        }
        return try note.parameters(options).merging(["revision": .string(notesUUID(revision)), "date": value]) { _, new in new }
    }
}

struct NotesDeleteCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete one note with its current revision")
    @OptionGroup var note: NoteIDOptions
    @Option var revision: String
    @OptionGroup var options: GlobalOptions
    var method: String {
        "notes.delete"
    }

    func parameters() throws -> [String: JSONValue] {
        try note.parameters(options).merging(["revision": .string(notesUUID(revision))]) { _, new in new }
    }
}

struct NotesPatchCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "patch", abstract: "Apply incremental RoomNoteContentPatch blocks to a note with revision check")
    @OptionGroup var note: NoteIDOptions
    @Option var revision: String
    @Option(name: [.customLong("file"), .customLong("operations-file")], help: "JSON file encoding RoomNoteContentPatch ({\"blocks\": [...]})") var file: String
    @OptionGroup var options: GlobalOptions
    var method: String {
        "notes.patch"
    }

    func parameters() throws -> [String: JSONValue] {
        let path = localCLIPath(file)
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard data.count <= 16 * 1_024 * 1_024 else { throw ValidationError("--file exceeds 16 MiB.") }
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        guard case let .object(obj) = decoded, case .array = obj["blocks"] else {
            throw ValidationError("--file must contain a RoomNoteContentPatch JSON object with a 'blocks' array.")
        }
        var extra: [String: JSONValue] = try [
            "revision": .string(notesUUID(revision)),
        ]
        if options.remoteHostID != nil {
            extra["patch"] = decoded
        } else {
            extra["patch_file"] = .string(path)
        }
        return try note.parameters(options).merging(extra) { _, new in new }
    }
}

struct NotesThumbnailCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "thumbnail", abstract: "Fetch a note attachment thumbnail (optionally writing PNG/JPEG bytes to --output)")
    @OptionGroup var note: NoteIDOptions
    @Option(name: .customLong("image-id"), help: "64-character hex image contentID (mutually exclusive with --index)") var imageID: String?
    @Option(name: .long, help: "Zero-based image attachment index (default 0; mutually exclusive with --image-id)") var index: Int?
    @Option(name: .long, help: "Optional local file path to save the thumbnail bytes") var output: String?
    @OptionGroup var options: GlobalOptions

    func validate() throws {
        if imageID != nil && index != nil {
            throw ValidationError("Specify either --image-id or --index, not both.")
        }
        if let index, index < 0 {
            throw ValidationError("--index must be a nonnegative integer.")
        }
    }

    func run() throws {
        var params = try note.parameters(options)
        if let imageID {
            params["image_id"] = try .string(notesContentID(imageID))
        } else {
            params["index"] = .int(index ?? 0)
        }
        let response = try executeLocalRequest(method: "notes.thumbnail", params: params, options: options, responseLimit: 16 * 1_024 * 1_024)
        if
            let output,
            let encoded = response.result?["data_base64"]?.stringValue,
            let bytes = Data(base64Encoded: encoded) {
            let dest = localCLIPath(output)
            try bytes.write(to: URL(fileURLWithPath: dest), options: .atomic)
            printResponse(.init(id: response.id, result: ["output": .string(dest), "bytes": .int(bytes.count)]), json: options.json)
        } else {
            printResponse(response, json: options.json)
        }
    }
}

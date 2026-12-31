#if os(iOS) || os(macOS)
    import Darwin
    import Dependencies
    import DependenciesMacros
    import Foundation
    import OSLog

    public struct VoiceInputDebugLogSummary: Equatable, Sendable {
        public let currentFileURL: URL?
        public let directoryURL: URL?
        public let currentFileExists: Bool
        public let directoryExists: Bool
        public let fileCount: Int
        public let totalBytes: UInt64

        public static let empty = Self(
            currentFileURL: nil,
            directoryURL: nil,
            currentFileExists: false,
            directoryExists: false,
            fileCount: 0,
            totalBytes: 0
        )

        public var hasLogs: Bool {
            fileCount > 0 && totalBytes > 0
        }

        public var hasFiles: Bool {
            fileCount > 0
        }

        public init(
            currentFileURL: URL?,
            directoryURL: URL?,
            currentFileExists: Bool,
            directoryExists: Bool,
            fileCount: Int,
            totalBytes: UInt64
        ) {
            self.currentFileURL = currentFileURL
            self.directoryURL = directoryURL
            self.currentFileExists = currentFileExists
            self.directoryExists = directoryExists
            self.fileCount = fileCount
            self.totalBytes = totalBytes
        }
    }

    package enum VoiceInputDebugLogError: LocalizedError, Equatable {
        case missingE2EStateRoot
        case recordTooLarge
        case invalidJSONLine
        case writeFailed

        package var errorDescription: String? {
            switch self {
            case .missingE2EStateRoot:
                "Voice input debug logging is unavailable because --ctrlx-state-root was not provided in E2E mode."
            case .recordTooLarge:
                "The voice input debug record exceeds the per-file size limit."
            case .invalidJSONLine:
                "The encoded voice input debug record contains an unexpected newline."
            case .writeFailed:
                "Could not write the voice input debug log file."
            }
        }
    }

    @DependencyClient
    public struct VoiceInputDebugLogClient: Sendable {
        public var currentFileURL: @Sendable () -> URL? = { nil }
        public var enqueueAppend: @Sendable (_ entry: VoiceInputDebugLogEntry) -> Void = { _ in }
        public var append: @Sendable (_ entry: VoiceInputDebugLogEntry) async throws -> Void = { _ in }
        public var summary: @Sendable () async -> VoiceInputDebugLogSummary = { .empty }
        public var exportData: @Sendable () async throws -> Data = { Data() }
        public var clear: @Sendable () async throws -> Void = { }
    }

    extension VoiceInputDebugLogClient: DependencyKey {
        public static let defaultMaximumFileBytes: UInt64 = 2 * 1_024 * 1_024

        public static let liveValue: Self = {
            let store = VoiceInputDebugLogStore(
                directoryResolver: { try Self.directory() },
                maximumFileBytes: defaultMaximumFileBytes
            )
            return store.client
        }()

        public static let testValue = Self(
            currentFileURL: { nil },
            enqueueAppend: { _ in },
            append: { _ in },
            summary: { .empty },
            exportData: { Data() },
            clear: { }
        )

        public static let previewValue: Self = testValue

        package static func fileBacked(
            directory: URL,
            maximumFileBytes: UInt64 = defaultMaximumFileBytes,
            protectFile: (@Sendable (URL) throws -> Void)? = nil
        ) -> Self {
            let store = VoiceInputDebugLogStore(
                directoryResolver: { directory },
                maximumFileBytes: maximumFileBytes,
                protectFile: protectFile ?? VoiceInputDebugLogStore.defaultProtectFile
            )
            return store.client
        }

        package static func fileBacked(
            directoryResolver: @escaping @Sendable () throws -> URL,
            maximumFileBytes: UInt64 = defaultMaximumFileBytes,
            protectFile: (@Sendable (URL) throws -> Void)? = nil
        ) -> Self {
            let store = VoiceInputDebugLogStore(
                directoryResolver: directoryResolver,
                maximumFileBytes: maximumFileBytes,
                protectFile: protectFile ?? VoiceInputDebugLogStore.defaultProtectFile
            )
            return store.client
        }

        package static func directory(
            arguments: [String] = CommandLine.arguments,
            home: URL? = nil
        ) throws -> URL {
            let stateRoot: String? = arguments.firstIndex(of: "--ctrlx-state-root").flatMap { index in
                guard index + 1 < arguments.count else { return nil }
                let value = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
            if arguments.contains("--e2e-test") {
                guard let stateRoot else {
                    throw VoiceInputDebugLogError.missingE2EStateRoot
                }
                return URL(fileURLWithPath: stateRoot, isDirectory: true)
                    .appendingPathComponent("voice-input-diagnostics", isDirectory: true)
            }
            if let stateRoot {
                return URL(fileURLWithPath: stateRoot, isDirectory: true)
                    .appendingPathComponent("voice-input-diagnostics", isDirectory: true)
            }
            #if os(macOS)
                let baseHome = home ?? FileManager.default.homeDirectoryForCurrentUser
                return baseHome.appendingPathComponent("Library/Logs/CtrlX/VoiceInput", isDirectory: true)
            #else
                return URL.applicationSupportDirectory
                    .appendingPathComponent("CtrlX/VoiceInput", isDirectory: true)
            #endif
        }
    }

    /// FIFO-ordered disk store for voice debug JSONL files.
    /// Synchronously chains every append, summary, export and clear onto a single
    /// task tail so fire-and-forget writes from `@MainActor` can never race with
    /// immediate `clear()` or `exportData()` calls.
    final private class VoiceInputDebugLogStore: @unchecked Sendable {
        private static let rotatedFileNames = [
            "voice-current.jsonl",
            "voice-previous.jsonl",
            "voice-older.jsonl",
        ]
        private static let chronologicalFileNames = [
            "voice-older.jsonl",
            "voice-previous.jsonl",
            "voice-current.jsonl",
        ]

        private let directoryResolver: @Sendable () throws -> URL
        private let maximumFileBytes: UInt64
        private let protectFile: @Sendable (URL) throws -> Void
        private let queueLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        private let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "com.jicezeng.ctrlx",
            category: "VoiceInputDebugLog"
        )

        package init(
            directoryResolver: @escaping @Sendable () throws -> URL,
            maximumFileBytes: UInt64,
            protectFile: @escaping @Sendable (URL) throws -> Void = VoiceInputDebugLogStore.defaultProtectFile
        ) {
            self.directoryResolver = directoryResolver
            self.maximumFileBytes = maximumFileBytes
            self.protectFile = protectFile
        }

        package static func defaultProtectFile(at url: URL) throws {
            #if os(iOS)
                let files = FileManager.default
                let attributes = try files.attributesOfItem(atPath: url.path)
                guard (attributes[.type] as? FileAttributeType) == .typeRegular else {
                    throw VoiceInputDebugLogError.writeFailed
                }
                if (attributes[.protectionKey] as? FileProtectionType) != .completeUnlessOpen {
                    try files.setAttributes(
                        [.protectionKey: FileProtectionType.completeUnlessOpen],
                        ofItemAtPath: url.path
                    )
                }
            #else
                _ = url
            #endif
        }

        package var client: VoiceInputDebugLogClient {
            VoiceInputDebugLogClient(
                currentFileURL: { [self] in
                    (try? self.directoryResolver())?.appendingPathComponent(Self.rotatedFileNames[0])
                },
                enqueueAppend: { [self] entry in
                    _ = self.enqueue {
                        do {
                            try self.appendSync(entry)
                        } catch {
                            self.logger.error("Could not persist voice debug log: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                },
                append: { [self] entry in
                    let result = await self.enqueue { () -> Result<Void, Error> in
                        Result { try self.appendSync(entry) }
                    }.value
                    try result.get()
                },
                summary: { [self] in
                    await self.enqueue { self.summarySync() }.value
                },
                exportData: { [self] in
                    let result = await self.enqueue { () -> Result<Data, Error> in
                        Result { try self.exportDataSync() }
                    }.value
                    return try result.get()
                },
                clear: { [self] in
                    let result = await self.enqueue { () -> Result<Void, Error> in
                        Result { try self.clearSync() }
                    }.value
                    try result.get()
                }
            )
        }

        private func enqueue<T: Sendable>(
            _ work: @escaping @Sendable () -> T
        ) -> Task<T, Never> {
            queueLock.withLock { tail in
                let previous = tail
                let task = Task.detached(priority: .utility) {
                    await previous?.value
                    return work()
                }
                tail = Task.detached(priority: .utility) {
                    _ = await task.value
                }
                return task
            }
        }

        private enum EntryKind {
            case missing
            case regular(size: UInt64)
            case directory
            case other
        }

        private func entryKind(at url: URL) throws -> EntryKind {
            var info = stat()
            if Darwin.lstat(url.path, &info) != 0 {
                if errno == ENOENT || errno == ENOTDIR {
                    return .missing
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                return .regular(size: UInt64(max(0, info.st_size)))
            case S_IFDIR:
                return .directory
            default:
                return .other
            }
        }

        private func removeRegularFileIfPresent(at url: URL) throws {
            guard case .regular = try entryKind(at: url) else {
                return
            }
            if Darwin.unlink(url.path) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        private func readRegularFile(at url: URL) throws -> Data? {
            guard case .regular = try entryKind(at: url) else {
                return nil
            }
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else {
                if errno == ENOENT || errno == ELOOP || errno == EISDIR {
                    return nil
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                return nil
            }
            return try handle.readToEnd() ?? Data()
        }

        private func appendSync(_ entry: VoiceInputDebugLogEntry) throws {
            let data = try entry.jsonLineData()
            guard UInt64(data.count) + 1 <= maximumFileBytes else {
                throw VoiceInputDebugLogError.recordTooLarge
            }
            guard !data.contains(0x0A), !data.contains(0x0D) else {
                throw VoiceInputDebugLogError.invalidJSONLine
            }
            let directory = try directoryResolver()
            let files = FileManager.default
            try prepareDirectory(directory, files: files)

            let paths = Self.rotatedFileNames.map { directory.appendingPathComponent($0) }
            let current = paths[0]
            var existedBeforeOpen = false
            switch try entryKind(at: current) {
            case .missing:
                break
            case let .regular(size):
                if size + UInt64(data.count) + 1 > maximumFileBytes {
                    let previousKind = try entryKind(at: paths[1])
                    let olderKind = try entryKind(at: paths[2])
                    switch previousKind {
                    case .missing,
                         .regular:
                        break
                    case .directory,
                         .other:
                        throw VoiceInputDebugLogError.writeFailed
                    }
                    switch olderKind {
                    case .missing,
                         .regular:
                        break
                    case .directory,
                         .other:
                        throw VoiceInputDebugLogError.writeFailed
                    }
                    if case .regular = olderKind {
                        try removeRegularFileIfPresent(at: paths[2])
                    }
                    if case .regular = previousKind {
                        try files.moveItem(at: paths[1], to: paths[2])
                    }
                    try files.moveItem(at: current, to: paths[1])
                } else {
                    existedBeforeOpen = true
                }
            case .directory,
                 .other:
                throw VoiceInputDebugLogError.writeFailed
            }

            let fd = Darwin.open(current.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
            guard fd >= 0 else {
                throw VoiceInputDebugLogError.writeFailed
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                throw VoiceInputDebugLogError.writeFailed
            }
            do {
                try protectFile(current)
            } catch {
                try? handle.close()
                if !existedBeforeOpen, info.st_size == 0 {
                    try? removeRegularFileIfPresent(at: current)
                }
                throw error
            }
            try handle.write(contentsOf: data + Data([0x0A]))
        }

        private func summarySync() -> VoiceInputDebugLogSummary {
            guard let directory = try? directoryResolver() else {
                return .empty
            }
            let currentURL = directory.appendingPathComponent(Self.rotatedFileNames[0])
            guard case .directory = try? entryKind(at: directory) else {
                return VoiceInputDebugLogSummary(
                    currentFileURL: currentURL,
                    directoryURL: directory,
                    currentFileExists: false,
                    directoryExists: false,
                    fileCount: 0,
                    totalBytes: 0
                )
            }

            var currentFileExists = false
            var fileCount = 0
            var totalBytes: UInt64 = 0
            for (index, name) in Self.rotatedFileNames.enumerated() {
                let url = directory.appendingPathComponent(name)
                guard case let .regular(size) = try? entryKind(at: url) else { continue }
                if index == 0 {
                    currentFileExists = true
                }
                fileCount += 1
                totalBytes += size
            }
            return VoiceInputDebugLogSummary(
                currentFileURL: currentURL,
                directoryURL: directory,
                currentFileExists: currentFileExists,
                directoryExists: true,
                fileCount: fileCount,
                totalBytes: totalBytes
            )
        }

        private func exportDataSync() throws -> Data {
            let directory = try directoryResolver()
            switch try entryKind(at: directory) {
            case .missing:
                return Data()
            case .directory:
                break
            case .regular,
                 .other:
                throw VoiceInputDebugLogError.writeFailed
            }
            var combined = Data()
            for name in Self.chronologicalFileNames {
                let url = directory.appendingPathComponent(name)
                guard let chunk = try readRegularFile(at: url), !chunk.isEmpty else { continue }
                combined.append(chunk)
                if chunk.last != 0x0A {
                    combined.append(0x0A)
                }
            }
            return combined
        }

        private func clearSync() throws {
            let directory = try directoryResolver()
            switch try entryKind(at: directory) {
            case .missing:
                return
            case .directory:
                break
            case .regular,
                 .other:
                throw VoiceInputDebugLogError.writeFailed
            }
            for name in Self.rotatedFileNames {
                let url = directory.appendingPathComponent(name)
                try removeRegularFileIfPresent(at: url)
            }
        }

        private func prepareDirectory(_ directory: URL, files: FileManager) throws {
            switch try entryKind(at: directory) {
            case .missing:
                try files.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                guard case .directory = try entryKind(at: directory) else {
                    throw VoiceInputDebugLogError.writeFailed
                }
            case .directory:
                break
            case .regular,
                 .other:
                throw VoiceInputDebugLogError.writeFailed
            }
            #if os(macOS)
                try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            #elseif os(iOS)
                var mutableDirectory = directory
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try mutableDirectory.setResourceValues(values)
            #endif
        }
    }

    /// Writes exported debug JSONL bytes to a fixed filename inside a unique temporary
    /// directory so concurrent shares never overwrite each other and iOS ShareLink / AirDrop
    /// preserve `ctrlx-voice-debug.jsonl` instead of synthesizing `(null)-...`.
    package enum VoiceInputDebugLogFileExporter {
        package static let fileName = "ctrlx-voice-debug.jsonl"
        package static let containerDirectoryName = "ctrlx-voice-debug-exports"
        package static let defaultStaleAge: TimeInterval = 3_600

        package struct ExportedFile: Equatable, Sendable {
            package let directoryURL: URL
            package let fileURL: URL

            package func cleanup() {
                try? FileManager.default.removeItem(at: directoryURL)
            }
        }

        package static func writeExportFile(
            data: Data,
            baseTemporaryDirectory: URL = FileManager.default.temporaryDirectory,
            protectFile: (URL) throws -> Void = VoiceInputDebugLogStore.defaultProtectFile
        ) throws -> ExportedFile {
            let files = FileManager.default
            let container = baseTemporaryDirectory
                .appendingPathComponent(containerDirectoryName, isDirectory: true)
            try files.createDirectory(
                at: container,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let directoryURL = container.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try files.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let fileURL = directoryURL.appendingPathComponent(fileName, isDirectory: false)
            do {
                let options: Data.WritingOptions
                #if os(iOS)
                    options = [.atomic, .completeFileProtectionUnlessOpen]
                #else
                    options = [.atomic]
                #endif
                try data.write(to: fileURL, options: options)
                #if os(macOS)
                    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
                #endif
                try protectFile(fileURL)
                return ExportedFile(directoryURL: directoryURL, fileURL: fileURL)
            } catch {
                try? files.removeItem(at: directoryURL)
                throw error
            }
        }

        package static func pruneStaleExports(
            in baseTemporaryDirectory: URL = FileManager.default.temporaryDirectory,
            olderThan age: TimeInterval = defaultStaleAge,
            now: Date = Date()
        ) {
            let files = FileManager.default
            let container = baseTemporaryDirectory
                .appendingPathComponent(containerDirectoryName, isDirectory: true)
            guard
                let children = try? files.contentsOfDirectory(
                    at: container,
                    includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
                    options: [.skipsSubdirectoryDescendants]
                ) else { return }
            for child in children {
                let values = try? child.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
                let timestamp = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
                if now.timeIntervalSince(timestamp) >= age {
                    try? files.removeItem(at: child)
                }
            }
        }
    }
#endif

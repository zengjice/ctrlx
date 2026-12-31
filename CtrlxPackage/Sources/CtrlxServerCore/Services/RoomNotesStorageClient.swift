#if os(macOS)
    import Darwin
    import Dependencies
    import DependenciesMacros
    import Foundation
    import os.lock

    /// Persists Room notes in an atomic file outside `UserDefaults` so rich notes
    /// with inline images never trip macOS's 4 MiB `CFPreferences` cap.
    @DependencyClient
    public struct RoomNotesStorageClient: Sendable {
        /// A prepared write whose slow I/O has finished outside the live archive
        /// and can now be atomically published or discarded.
        public struct StagedWrite: Sendable {
            public var commit: @Sendable () throws -> Void
            public var discard: @Sendable () -> Void

            public init(
                commit: @escaping @Sendable () throws -> Void,
                discard: @escaping @Sendable () -> Void = { }
            ) {
                self.commit = commit
                self.discard = discard
            }
        }

        public var load: @Sendable () throws -> Data?
        public var save: @Sendable (_ data: Data?) throws -> Void
        public var stage: (@Sendable (_ data: Data?) throws -> StagedWrite)?
    }

    extension RoomNotesStorageClient: DependencyKey {
        public static let liveValue: Self = {
            let arguments = CommandLine.arguments
            let override = arguments.firstIndex(of: "--ctrlx-state-root").flatMap { index -> URL? in
                guard index + 1 < arguments.count, !arguments[index + 1].isEmpty else { return nil }
                return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
            }
            return fileBacked(
                url: CtrlxPaths(stateRootOverride: override).stateRoot.appendingPathComponent("agent-notes.json")
            )
        }()

        public static var previewValue: Self {
            .inMemory()
        }

        public static var testValue: Self {
            .inMemory()
        }

        public static func fileBacked(url: URL) -> Self {
            let lock = OSAllocatedUnfairLock()
            return Self(
                load: {
                    try lock.withLock {
                        do {
                            return try Data(contentsOf: url)
                        } catch let error as NSError
                            where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                            return nil
                        }
                    }
                },
                save: { data in
                    try lock.withLock {
                        let manager = FileManager.default
                        if let data {
                            try manager.createDirectory(
                                at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true
                            )
                            try data.write(to: url, options: .atomic)
                        } else {
                            do {
                                try manager.removeItem(at: url)
                            } catch let error as NSError
                                where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                                // Already absent
                            }
                        }
                    }
                },
                stage: { data in
                    guard let data else {
                        return StagedWrite(commit: {
                            try lock.withLock {
                                do {
                                    try FileManager.default.removeItem(at: url)
                                } catch let error as NSError
                                    where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                                    // Already absent
                                }
                            }
                        })
                    }
                    let directory = url.deletingLastPathComponent()
                    try FileManager.default.createDirectory(
                        at: directory,
                        withIntermediateDirectories: true
                    )
                    let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
                    do {
                        try data.write(to: tempURL)
                    } catch {
                        try? FileManager.default.removeItem(at: tempURL)
                        throw error
                    }
                    return StagedWrite(
                        commit: {
                            try lock.withLock {
                                let result = tempURL.path.withCString { source in
                                    url.path.withCString { destination in
                                        Darwin.rename(source, destination)
                                    }
                                }
                                if result != 0 {
                                    let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                                    try? FileManager.default.removeItem(at: tempURL)
                                    throw POSIXError(code)
                                }
                            }
                        },
                        discard: {
                            try? FileManager.default.removeItem(at: tempURL)
                        }
                    )
                }
            )
        }

        public static func inMemory(_ initial: Data? = nil) -> Self {
            let storage = OSAllocatedUnfairLock<Data?>(initialState: initial)
            return Self(
                load: { storage.withLock { $0 } },
                save: { data in storage.withLock { $0 = data } },
                stage: { data in
                    StagedWrite(commit: {
                        storage.withLock { $0 = data }
                    })
                }
            )
        }
    }
#endif

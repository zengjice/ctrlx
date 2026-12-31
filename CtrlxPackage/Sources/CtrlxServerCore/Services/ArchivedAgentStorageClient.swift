#if os(macOS)
    import Darwin
    import Dependencies
    import DependenciesMacros
    import Foundation
    import os.lock

    /// Persists Host-owned archived Agent tabs in an atomic file outside `UserDefaults`.
    @DependencyClient
    public struct ArchivedAgentStorageClient: Sendable {
        public var load: @Sendable () throws -> Data?
        public var save: @Sendable (_ data: Data?) throws -> Void
    }

    extension ArchivedAgentStorageClient: DependencyKey {
        public static let liveValue: Self = {
            let arguments = CommandLine.arguments
            let override = arguments.firstIndex(of: "--ctrlx-state-root").flatMap { index -> URL? in
                guard index + 1 < arguments.count, !arguments[index + 1].isEmpty else { return nil }
                return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
            }
            return fileBacked(
                url: CtrlxPaths(stateRootOverride: override).stateRoot.appendingPathComponent("agent-archives.json")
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
                                where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                                // Already absent
                            }
                        }
                    }
                }
            )
        }

        public static func inMemory(_ initial: Data? = nil) -> Self {
            let storage = OSAllocatedUnfairLock<Data?>(initialState: initial)
            return Self(
                load: { storage.withLock { $0 } },
                save: { data in storage.withLock { $0 = data } }
            )
        }
    }
#endif

#if os(macOS)
    import Darwin
    import Dependencies
    import DependenciesMacros
    import Foundation

    @DependencyClient
    public struct AppTemporaryDirectoryClient: Sendable {
        public var directory: @Sendable () throws -> URL
        public var repairInheritedUpdaterDirectory: @Sendable () throws -> Void

        public static func prepareForLaunch() -> Bool {
            do {
                try liveValue.repairInheritedUpdaterDirectory()
                return true
            } catch {
                fputs("Cannot initialize CtrlX temporary directory: \(error.localizedDescription)\n", stderr)
                return false
            }
        }

        package static func isUpdaterDirectory(_ path: String) -> Bool {
            let prefix = "ctrlx-app-update-"
            return path.split(separator: "/").contains { component in
                component.hasPrefix(prefix) && UUID(uuidString: String(component.dropFirst(prefix.count))) != nil
            }
        }

        package static func directory(inherited: String?, system: () throws -> String) throws -> URL {
            if let inherited, !inherited.isEmpty, !isUpdaterDirectory(inherited) {
                return URL(fileURLWithPath: inherited, isDirectory: true)
            }
            return try URL(fileURLWithPath: system(), isDirectory: true)
        }

        private static func systemDirectory() throws -> String {
            let size = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
            guard size > 1 else { throw POSIXError(.EIO) }
            var buffer = [CChar](repeating: 0, count: size)
            guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, size) == size else { throw POSIXError(.EIO) }
            return String(cString: buffer)
        }
    }

    extension AppTemporaryDirectoryClient: DependencyKey {
        public static let liveValue = Self(directory: {
            try directory(inherited: getenv("TMPDIR").map { String(cString: $0) }, system: systemDirectory)
        }, repairInheritedUpdaterDirectory: {
            let inherited = getenv("TMPDIR").map { String(cString: $0) }
            if let inherited, !inherited.isEmpty, !isUpdaterDirectory(inherited) {
                return
            }
            // Run before Foundation caches a temporary directory or starts child processes.
            let system = try systemDirectory()
            guard setenv("TMPDIR", system, 1) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        })

        public static let testValue = Self(directory: liveValue.directory, repairInheritedUpdaterDirectory: { })
    }
#endif

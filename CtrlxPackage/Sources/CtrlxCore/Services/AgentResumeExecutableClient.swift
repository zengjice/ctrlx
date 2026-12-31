import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
public struct AgentResumeExecutableClient: Sendable {
    public var resolve: @Sendable (_ recorded: String?, _ configured: String) async throws -> String

    /// Recognizes in-place self-updater backups such as `agy.1797925193560694000.old`
    /// and returns the original base filename (`agy`).
    public static func updaterBackupBaseName(for fileName: String) -> String? {
        guard let match = fileName.wholeMatch(of: /(.+)\.([0-9]+)\.old/) else { return nil }
        let base = String(match.output.1)
        guard !base.isEmpty, base != ".", base != "..", !base.contains("/") else { return nil }
        return base
    }

    /// Excludes directories (which carry `+x` search bits on POSIX) while keeping
    /// symlinks that resolve to executable non-directory files.
    public static func isExecutableFile(atPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }
}

extension AgentResumeExecutableClient: DependencyKey {
    public static let liveValue = live(inheritedPath: ProcessInfo.processInfo.environment["PATH"], isExecutable: isExecutableFile(atPath:))

    public static let testValue = Self(resolve: { recorded, configured in recorded ?? configured })

    package static func live(
        inheritedPath: String?,
        isExecutable: @escaping @Sendable (String) -> Bool,
        resolvePath: @escaping @Sendable (String) -> String = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
    ) -> Self {
        Self(resolve: { recorded, configured in
            func resolveConfigured() -> String? {
                guard !configured.isEmpty else { return nil }
                if configured.hasPrefix("/") {
                    return isExecutable(configured) ? configured : nil
                }
                if !configured.contains("/") {
                    #if os(macOS)
                        @Dependency(LoginShellPath.self) var shellPath
                        let path = ProcessRunner.effectivePath(resolved: shellPath.resolve(), inherited: inheritedPath)
                    #else
                        let path = inheritedPath ?? ""
                    #endif
                    for root in path.split(separator: ":") where root.hasPrefix("/") {
                        let candidate = URL(fileURLWithPath: String(root)).appendingPathComponent(configured).path
                        if isExecutable(candidate) {
                            return candidate
                        }
                    }
                }
                return nil
            }

            if let recorded, recorded.hasPrefix("/") {
                let recordedURL = URL(fileURLWithPath: recorded)
                if let backupBase = updaterBackupBaseName(for: recordedURL.lastPathComponent) {
                    let configuredName = configured.isEmpty ? nil : URL(fileURLWithPath: configured).lastPathComponent
                    let configuredBackup = configuredName.flatMap(updaterBackupBaseName(for:)) != nil
                    let resolvedConfigured = configuredBackup ? resolveConfigured() : nil
                    if let resolvedConfigured, resolvePath(resolvedConfigured) == resolvePath(recorded) {
                        return resolvedConfigured
                    }
                    let sibling = recordedURL.deletingLastPathComponent().appendingPathComponent(backupBase).path
                    if isExecutable(sibling) {
                        return sibling
                    }
                    if let resolved = configuredBackup ? resolvedConfigured : resolveConfigured() {
                        return resolved
                    }
                    throw ProcessRunnerError.executableNotFound(path: configured)
                }
                if isExecutable(recorded) {
                    return recorded
                }
            }
            if let resolvedConfigured = resolveConfigured() {
                return resolvedConfigured
            }
            throw ProcessRunnerError.executableNotFound(path: configured)
        })
    }
}

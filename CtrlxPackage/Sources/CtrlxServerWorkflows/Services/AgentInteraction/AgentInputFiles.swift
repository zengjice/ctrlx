import CtrlxServerCore
import Foundation

package actor AgentInputFiles {
    package nonisolated let directory: URL
    private let beforeCreate: (@Sendable () async -> Void)?

    package init(directory: URL, beforeCreate: (@Sendable () async -> Void)? = nil) {
        self.directory = directory
        self.beforeCreate = beforeCreate
    }

    package func create(_ text: String) async throws -> URL {
        await beforeCreate?()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(UUID().uuidString)
        try Data(text.utf8).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    package func remove(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }
}

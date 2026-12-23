import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon

struct AgentResumeExecutableTests {
    #if os(macOS)
        @Test("A removed CLI resolves from Homebrew when login-shell PATH fails and the GUI PATH is minimal", arguments: [nil, ""] as [String?])
        func minimalGUIPath(resolvedPath: String?) async throws {
            try await withDependencies {
                $0[LoginShellPath.self].resolve = { resolvedPath }
            } operation: {
                let client = AgentResumeExecutableClient.live(inheritedPath: "/usr/bin:/bin:/usr/sbin:/sbin", isExecutable: {
                    $0 == "/opt/homebrew/bin/codex"
                })
                let resolved = try await client.resolve("/removed/version/codex", "codex")
                #expect(resolved == "/opt/homebrew/bin/codex")
                await #expect(throws: ProcessRunnerError.self) { try await client.resolve("/removed/version/codex", "missing-agent") }
            }
        }
    #endif

    @Test("Removed versioned binaries fall back only to the configured executable")
    func replacement() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = directory.appendingPathComponent("old-agent")
        let replacement = directory.appendingPathComponent("agent")
        for file in [old, replacement] {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        let client = AgentResumeExecutableClient.liveValue
        #expect(try await client.resolve(old.path, replacement.path) == old.path)
        try FileManager.default.removeItem(at: old)
        #expect(try await client.resolve(old.path, replacement.path) == replacement.path)
        #if os(macOS)
            try await withDependencies {
                $0[LoginShellPath.self].resolve = { directory.path }
            } operation: {
                let resolved = try await client.resolve(old.path, "agent")
                #expect(resolved == replacement.path)
                await #expect(throws: ProcessRunnerError.self) { try await client.resolve(old.path, "missing") }
            }
        #endif
        await #expect(throws: ProcessRunnerError.self) { try await client.resolve(old.path, directory.appendingPathComponent("missing").path) }
    }

    @Test("Updater backup filenames normalize only numeric .old suffixes")
    func updaterBackupBaseName() {
        #expect(AgentResumeExecutableClient.updaterBackupBaseName(for: "agy.1797925193560694000.old") == "agy")
        #expect(AgentResumeExecutableClient.updaterBackupBaseName(for: "custom-agy.123.old") == "custom-agy")
        for nonBackup in ["agy", "codex", "2.1.310", "agy.old", "agy.abc.old", "agy.1797925193560694000.OLD", ".123.old", "..123.old", "...123.old"] {
            #expect(AgentResumeExecutableClient.updaterBackupBaseName(for: nonBackup) == nil)
        }
    }

    @Test("Persisted updater .old backups resolve to the sibling or PATH executable, never relaunching .old")
    func updaterBackupRecordedExecutable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-backup-exec-\(UUID())")
        let fallbackDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-backup-fallback-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fallbackDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: fallbackDirectory)
        }
        let backup = directory.appendingPathComponent("agy.1797925193560694000.old")
        let active = directory.appendingPathComponent("agy")
        let fallback = fallbackDirectory.appendingPathComponent("agy")
        for file in [backup, active, fallback] {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        let client = AgentResumeExecutableClient.liveValue
        // Even while `.old` remains executable on disk, prefer the active sibling.
        #expect(try await client.resolve(backup.path, "agy") == active.path)
        #expect(try await client.resolve(backup.path, active.path) == active.path)
        // Explicit user configuration pointing directly to `.old` is still honored.
        #expect(try await client.resolve(backup.path, backup.path) == backup.path)
        // If the sibling is gone, fall through to `configured` on PATH instead of `.old`.
        try FileManager.default.removeItem(at: active)
        #if os(macOS)
            try await withDependencies {
                $0[LoginShellPath.self].resolve = { fallbackDirectory.path }
            } operation: {
                let resolved = try await client.resolve(backup.path, "agy")
                #expect(resolved == fallback.path)
                await #expect(throws: ProcessRunnerError.self) { try await client.resolve(backup.path, "missing-agy") }
            }
        #endif
    }

    @Test("A directory with the same basename never shadows a valid fallback executable; symlinks to executable files remain valid")
    func directoryDoesNotShadowFallbackExecutable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-exec-dir-\(UUID())")
        let recordedDirectory = root.appendingPathComponent("recorded")
        let fallbackDirectory = root.appendingPathComponent("fallback")
        try FileManager.default.createDirectory(at: recordedDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fallbackDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let backup = recordedDirectory.appendingPathComponent("agy.123.old")
        let siblingDirectory = recordedDirectory.appendingPathComponent("agy")
        try FileManager.default.createDirectory(at: siblingDirectory, withIntermediateDirectories: true)
        let fallback = fallbackDirectory.appendingPathComponent("agy")
        try Data("#!/bin/sh\nprintf '1.6.3\\n'\n".utf8).write(to: fallback)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fallback.path)

        let client = AgentResumeExecutableClient.liveValue
        // Directory at `recorded/agy` must be skipped for both absolute config and PATH fallback.
        #expect(try await client.resolve(backup.path, fallback.path) == fallback.path)
        #if os(macOS)
            try await withDependencies {
                $0[LoginShellPath.self].resolve = { fallbackDirectory.path }
            } operation: {
                let resolved = try await client.resolve(backup.path, "agy")
                #expect(resolved == fallback.path)
            }
        #endif

        // Replacing the directory with a symlink to a valid executable file restores sibling priority.
        try FileManager.default.removeItem(at: siblingDirectory)
        try FileManager.default.createSymbolicLink(at: siblingDirectory, withDestinationURL: fallback)
        #expect(try await client.resolve(backup.path, "agy") == siblingDirectory.path)
    }

    @Test("Explicit backup configuration matches only the configured file, never a same-named backup in another directory")
    func explicitBackupDistinguishesDirectories() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-exec-same-name-\(UUID())")
        let dirA = root.appendingPathComponent("a")
        let dirB = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let backupA = dirA.appendingPathComponent("agy.123.old")
        let backupB = dirB.appendingPathComponent("agy.123.old")
        for file in [backupA, backupB] {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }

        let client = AgentResumeExecutableClient.liveValue
        // A has no active `agy`: configuring B (absolute or via PATH) must select B, never A.
        #expect(try await client.resolve(backupA.path, backupB.path) == backupB.path)
        #expect(try await client.resolve(backupA.path, backupA.path) == backupA.path)
        #if os(macOS)
            try await withDependencies {
                $0[LoginShellPath.self].resolve = { dirB.path }
            } operation: {
                let resolved = try await client.resolve(backupA.path, "agy.123.old")
                #expect(resolved == backupB.path)
            }
            try await withDependencies {
                $0[LoginShellPath.self].resolve = { dirA.path }
            } operation: {
                let resolved = try await client.resolve(backupA.path, "agy.123.old")
                #expect(resolved == backupA.path)
            }
        #endif

        // When A also has an active sibling `agy`:
        // - explicit config targeting A still selects A's backup,
        // - config targeting B does NOT accidentally run A's backup (it prefers A's active sibling).
        let activeA = dirA.appendingPathComponent("agy")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: activeA)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: activeA.path)
        #expect(try await client.resolve(backupA.path, backupA.path) == backupA.path)
        #expect(try await client.resolve(backupA.path, backupB.path) == activeA.path)
        #if os(macOS)
            try await withDependencies {
                $0[LoginShellPath.self].resolve = { dirB.path }
            } operation: {
                let resolved = try await client.resolve(backupA.path, "agy.123.old")
                #expect(resolved == activeA.path)
            }
            try await withDependencies {
                $0[LoginShellPath.self].resolve = { dirA.path }
            } operation: {
                let resolved = try await client.resolve(backupA.path, "agy.123.old")
                #expect(resolved == backupA.path)
            }
        #endif
    }
}

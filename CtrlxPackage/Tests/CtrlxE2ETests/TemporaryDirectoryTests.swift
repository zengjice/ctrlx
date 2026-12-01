import CtrlxE2ELib
import Foundation
import Testing

struct E2ETemporaryDirectoryTests {
    @Test(arguments: [false, true])
    func updaterEnvironmentIsRepairedBeforeResolvingPaths(nested: Bool) async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        var inherited = fixture.appendingPathComponent("ctrlx-app-update-\(UUID())")
        if nested {
            inherited.appendPathComponent("TemporaryDirectory.child")
        }
        try FileManager.default.createDirectory(at: inherited, withIntermediateDirectories: true)

        let runner = ProcessRunner()
        let system = try await runner.runOrThrow("/usr/bin/getconf", arguments: ["DARWIN_USER_TEMP_DIR"])
        let expected = URL(fileURLWithPath: system.stdoutString).appendingPathComponent("e2e-screenshots").path
        let help = try await launchHelp(inherited: inherited.path)
        #expect(help.contains(expected))
        #expect(!help.contains("ctrlx-app-update-"))
    }

    @Test
    func intentionalTemporaryDirectoryIsPreserved() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let help = try await launchHelp(inherited: fixture.path)
        #expect(help.contains(fixture.appendingPathComponent("e2e-screenshots").path))
    }

    private func launchHelp(inherited: String) async throws -> String {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let binary = package.appendingPathComponent(".build/debug/CtrlxE2E")
        let result = try await ProcessRunner().runOrThrow(
            binary.path,
            arguments: ["--help"],
            environment: ["TMPDIR": inherited + "/"]
        )
        return result.stdoutString
    }

    private func makeFixture() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cx-e2e-temp-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

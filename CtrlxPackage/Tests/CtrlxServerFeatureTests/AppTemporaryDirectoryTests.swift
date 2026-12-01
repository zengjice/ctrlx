#if os(macOS)
    import CtrlxCommon
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxServerFeature

    struct AppTemporaryDirectoryTests {
        @Test(arguments: [
            "/var/folders/user/T/ctrlx-app-update-5CFD8D88-74ED-4FC8-8150-DAEA02A29583",
            "/private/var/folders/user/T/ctrlx-app-update-5CFD8D88-74ED-4FC8-8150-DAEA02A29583/TemporaryDirectory.child",
        ])
        func inheritedUpdaterDirectoryUsesSystemLocation(inherited: String) throws {
            let directory = try AppTemporaryDirectoryClient.directory(inherited: inherited, system: { "/var/folders/user/T/" })
            #expect(directory.path == "/var/folders/user/T")
        }

        @Test(arguments: ["/var/folders/user/T/", "/private/tmp/isolated e2e", "/tmp/ctrlx-app-update-tests-fixture"])
        func intentionalTemporaryDirectoriesArePreserved(inherited: String) throws {
            let directory = try AppTemporaryDirectoryClient.directory(inherited: inherited, system: {
                Issue.record("An intentional TMPDIR must not be replaced")
                return "/wrong"
            })
            #expect(directory.path == URL(fileURLWithPath: inherited).path)
        }

        @Test(arguments: [nil, ""] as [String?])
        func absentTemporaryDirectoryUsesSystemLocation(inherited: String?) throws {
            let directory = try AppTemporaryDirectoryClient.directory(inherited: inherited, system: { "/var/folders/user/T/" })
            #expect(directory.path == "/var/folders/user/T")
        }

        @MainActor
        @Test(arguments: [Int32(0), 19])
        func installerLocalTemporaryDirectoryAndCleanup(status: Int32) throws {
            let fixture = try Fixture(status: status)
            defer { fixture.remove() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", CtrlXAppUpdateService.installerRunner, fixture.script.path, fixture.root.path]
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == status)
            try fixture.verify()
        }

        @MainActor
        @Test("Installer cleanup preserves nonempty recovery data")
        func installerKeepsRecoveryPayload() throws {
            let fixture = try Fixture(status: 0)
            defer { fixture.remove() }
            var script = try String(contentsOf: fixture.script, encoding: .utf8)
            script = script.replacingOccurrences(of: "exit 0", with: "printf keep > \"$TMPDIR/recovery.log\"\nexit 0")
            try script.write(to: fixture.script, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", CtrlXAppUpdateService.installerRunner, fixture.script.path, fixture.root.path]
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            #expect(try String(contentsOf: fixture.root.appendingPathComponent("recovery.log"), encoding: .utf8) == "keep")
        }

        @MainActor
        @Test("Detached installer cleans up without an App monitor and never exports its staging TMPDIR")
        func detachedInstallerOwnsCleanup() async throws {
            let fixture = try Fixture(status: 0)
            defer { fixture.remove() }
            _ = try CtrlXAppUpdateService.launchDetachedInstaller(scriptURL: fixture.script, logURL: fixture.directory.appendingPathComponent("installer.log"), downloadRoot: fixture.root)
            for _ in 0..<100 where FileManager.default.fileExists(atPath: fixture.root.path) {
                try await Task.sleep(for: .milliseconds(20))
            }
            try fixture.verify()
        }

        @MainActor
        @Test(arguments: [false, true])
        func failedLaunchOnlyRemovesItsEmptyRoot(hasPayload: Bool) throws {
            struct Failure: Error { }
            let fixture = try Fixture(status: 0)
            defer { fixture.remove() }
            if hasPayload {
                try Data("keep".utf8).write(to: fixture.root.appendingPathComponent("recovery.log"))
            }
            #expect(throws: Failure.self) {
                try withDependencies {
                    $0[AppTemporaryDirectoryClient.self].directory = { throw Failure() }
                } operation: {
                    try CtrlXAppUpdateService.launchDetachedInstaller(scriptURL: fixture.script, logURL: fixture.directory.appendingPathComponent("installer.log"), downloadRoot: fixture.root)
                }
            }
            #expect(FileManager.default.fileExists(atPath: fixture.root.path) == hasPayload)
            #expect(FileManager.default.fileExists(atPath: fixture.script.path))
        }

        private struct Fixture {
            let directory: URL
            let root: URL
            let script: URL

            init(status: Int32) throws {
                self.directory = FileManager.default.temporaryDirectory.appendingPathComponent("updater launch \(UUID())")
                self.root = directory.appendingPathComponent("ctrlx-app-update-\(UUID())")
                self.script = directory.appendingPathComponent("installer with ' quote.sh")
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try """
                evidence=$(dirname "$TMPDIR")
                printf '%s' "$TMPDIR" > "$evidence/local-temp"
                printf '%s' "$#" > "$evidence/argument-count"
                inner=$(mktemp -d "$TMPDIR/ctrlx-install.XXXXXX")
                trap '/bin/rm -rf -- "$inner"' EXIT
                /bin/sh -c 'printf "%s" "${TMPDIR-unset}"' > "$evidence/child-temp"
                exit \(status)
                """.write(to: script, atomically: true, encoding: .utf8)
            }

            func verify() throws {
                #expect(!FileManager.default.fileExists(atPath: root.path))
                #expect(try String(contentsOf: directory.appendingPathComponent("local-temp"), encoding: .utf8) == root.path)
                #expect(try String(contentsOf: directory.appendingPathComponent("child-temp"), encoding: .utf8) == "unset")
                #expect(try String(contentsOf: directory.appendingPathComponent("argument-count"), encoding: .utf8) == "0")
                #expect(FileManager.default.fileExists(atPath: script.path))
            }

            func remove() {
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }
#endif

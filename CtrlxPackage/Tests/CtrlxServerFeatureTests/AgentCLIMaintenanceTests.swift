#if os(macOS)
    import CtrlxCommon
    import Darwin
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxServerFeature

    @Suite("Agent CLI update and launch repair")
    struct AgentCLIMaintenanceTests {
        private struct Fixture: Sendable {
            let root: URL
            let installation: AgentCLIManagedInstallation

            init(agent: InstallableAgentCLI = .codex, cask: String? = "codex") throws {
                self.root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-maintenance-\(UUID().uuidString)").resolvingSymlinksInPath()
                let binary: URL
                let launcher: URL
                if let cask {
                    binary = root.appendingPathComponent("Caskroom/\(cask)/1/\(agent == .codex ? "bin/codex" : "claude")")
                    launcher = root.appendingPathComponent("bin/\(agent.command)")
                } else {
                    binary = root.appendingPathComponent(agent == .codex ? ".codex/packages/standalone/releases/1/bin/codex" : agent == .claudeCode ? ".local/share/claude/versions/1" : ".local/bin/agy")
                    launcher = URL(fileURLWithPath: agent.nativePath(home: root))
                }
                try Self.writeExecutable(binary)
                if agent == .codex {
                    let package = binary.deletingLastPathComponent().deletingLastPathComponent()
                    try Self.writeExecutable(package.appendingPathComponent("bin/codex-code-mode-host"))
                    try Self.writeExecutable(package.appendingPathComponent("codex-path/rg"))
                }
                try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
                if launcher != binary {
                    try FileManager.default.createSymbolicLink(at: launcher, withDestinationURL: binary)
                }
                self.installation = try #require(AgentCLIManagedInstallation.discover(agent, launcherPath: launcher.path, home: root, brewPrefixes: [root.path]))
                for path in installation.quarantinePaths {
                    let value = Array("0081;fixture;CtrlX;".utf8)
                    let result = value.withUnsafeBytes { setxattr(path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) }
                    #expect(result == 0)
                }
            }

            static func writeExecutable(_ path: URL) throws {
                try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#!/bin/sh\necho fixture-version\n".utf8).write(to: path)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
            }

            func remove() {
                try? FileManager.default.removeItem(at: root)
            }
        }

        private actor Commands {
            struct Call: Sendable {
                let executable: String
                let arguments: [String]
                let environment: [String: String]
            }

            var calls: [Call] = []
            let failedSignature: String?
            init(failedSignature: String? = nil) {
                self.failedSignature = failedSignature
            }

            func run(_ executable: String, _ arguments: [String], _ environment: [String: String]) -> Int32 {
                calls.append(Call(executable: executable, arguments: arguments, environment: environment))
                if executable == "/usr/bin/codesign", arguments.last == failedSignature {
                    return 1
                }
                if executable == "/usr/bin/xattr", let path = arguments.last {
                    return removexattr(path, "com.apple.quarantine", 0)
                }
                return 0
            }

            nonisolated var client: AgentCLIProcessClient {
                .init(run: { executable, arguments, environment, _, output in
                    await output("fixture process output\n")
                    return await self.run(executable, arguments, environment)
                })
            }
        }

        @Test("Homebrew source and Claude release channel are preserved", arguments: ["codex", "claude-code", "claude-code@latest"])
        func homebrewUpdate(cask: String) async throws {
            let fixture = try Fixture(agent: cask == "codex" ? .codex : .claudeCode, cask: cask)
            defer { fixture.remove() }
            let commands = Commands()
            let updatedPackage = fixture.root.appendingPathComponent("Caskroom/\(cask)/2")
            try await withDependencies {
                $0[AgentCLIProcessClient.self] = .init(run: { executable, arguments, environment, _, _ in
                    if executable == fixture.root.appendingPathComponent("bin/brew").path {
                        try FileManager.default.copyItem(at: fixture.root.appendingPathComponent("Caskroom/\(cask)/1"), to: updatedPackage)
                        try FileManager.default.removeItem(atPath: fixture.installation.launcherPath)
                        try FileManager.default.createSymbolicLink(atPath: fixture.installation.launcherPath, withDestinationPath: updatedPackage.appendingPathComponent(cask == "codex" ? "bin/codex" : "claude").path)
                    }
                    return await commands.run(executable, arguments, environment)
                })
            } operation: {
                try await AgentCLIMaintenance.perform(.update, installation: fixture.installation, event: { _ in })
            }
            let calls = await commands.calls
            let upgrade = try #require(calls.first)
            #expect(upgrade.executable == fixture.root.appendingPathComponent("bin/brew").path)
            #expect(upgrade.arguments == ["upgrade", "--cask", cask])
            #expect(upgrade.environment["HOMEBREW_NO_INSTALL_CLEANUP"] == "1")
            #expect(upgrade.environment["HOMEBREW_FORCE_API_AUTO_UPDATE"] == "1")
            #expect(upgrade.environment["HOMEBREW_API_AUTO_UPDATE_SECS"] == "0")
            #expect(upgrade.environment["HOMEBREW_API_UPDATED"] == "")
            #expect(!calls.contains { $0.executable == "/usr/bin/curl" })
            let updated = try #require(fixture.installation.reloaded())
            #expect(updated.binaryPath != fixture.installation.binaryPath)
            #expect(getxattr(updated.binaryPath, "com.apple.quarantine", nil, 0, 0, 0) == -1)
            #expect(getxattr(fixture.installation.binaryPath, "com.apple.quarantine", nil, 0, 0, 0) >= 0)
            #expect(calls.filter { $0.executable == "/usr/bin/codesign" }.allSatisfy { $0.arguments.last?.hasPrefix(updatedPackage.path + "/") == true })
        }

        @Test("Native updates use the original home and the official updater", arguments: InstallableAgentCLI.allCases)
        func nativeUpdate(agent: InstallableAgentCLI) async throws {
            let fixture = try Fixture(agent: agent, cask: nil)
            defer { fixture.remove() }
            let commands = Commands()
            try await withDependencies { $0[AgentCLIProcessClient.self] = commands.client } operation: {
                try await AgentCLIMaintenance.perform(.update, installation: fixture.installation, event: { _ in })
            }
            let calls = await commands.calls
            if agent == .codex {
                let installer = try #require(calls.first { $0.executable == "/bin/sh" })
                #expect(installer.environment["CODEX_HOME"] == fixture.root.appendingPathComponent(".codex").path)
                #expect(installer.environment["CODEX_INSTALL_DIR"] == fixture.root.appendingPathComponent(".local/bin").path)
                #expect(installer.environment["CODEX_NON_INTERACTIVE"] == "1")
                #expect(calls.contains { $0.executable == "/usr/bin/curl" && $0.arguments.last == agent.installerURL })
            } else {
                #expect(calls.contains { $0.executable == fixture.installation.binaryPath && $0.arguments == ["update"] })
                #expect(!calls.contains { $0.executable == "/usr/bin/curl" })
            }
        }

        @Test("All signatures precede any quarantine change; unrelated files retain quarantine")
        func repairScope() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let unrelated = fixture.root.appendingPathComponent("unrelated")
            try Fixture.writeExecutable(unrelated)
            #expect(setxattr(unrelated.path, "com.apple.quarantine", "test", 4, 0, 0) == 0)
            let commands = Commands()
            try await withDependencies { $0[AgentCLIProcessClient.self] = commands.client } operation: {
                try await AgentCLIMaintenance.repair(fixture.installation, event: { _ in })
                // Idempotent repair should not attempt to remove an absent attribute.
                try await AgentCLIMaintenance.repair(fixture.installation, event: { _ in })
            }
            let calls = await commands.calls
            #expect(calls.prefix(3).allSatisfy { $0.executable == "/usr/bin/codesign" })
            #expect(calls.prefix(3).allSatisfy { $0.arguments.contains { $0.contains("2DC432GLL2") && $0.contains("identifier") } })
            let cleared = calls.filter { $0.executable == "/usr/bin/xattr" }
            #expect(cleared.compactMap { $0.arguments.last } == fixture.installation.quarantinePaths)
            #expect(cleared.allSatisfy { !$0.arguments.contains("-r") })
            #expect(getxattr(unrelated.path, "com.apple.quarantine", nil, 0, 0, 0) == 4)
        }

        @Test("A rejected helper signature leaves every quarantine attribute intact")
        func failedSignature() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let commands = Commands(failedSignature: fixture.installation.signedTools.last?.path)
            await withDependencies { $0[AgentCLIProcessClient.self] = commands.client } operation: {
                await #expect(throws: AgentCLIError.self) {
                    try await AgentCLIMaintenance.repair(fixture.installation, event: { _ in })
                }
            }
            #expect(await commands.calls.count == 3)
            for path in fixture.installation.quarantinePaths {
                #expect(getxattr(path, "com.apple.quarantine", nil, 0, 0, 0) >= 0)
            }
        }

        @Test("System codesign actually rejects an unsigned executable without clearing quarantine")
        func realSignatureRejection() async throws {
            let fixture = try Fixture(agent: .claudeCode, cask: nil)
            defer { fixture.remove() }
            await withDependencies {
                $0[AgentCLIProcessClient.self] = .liveValue
                $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
            } operation: {
                await #expect(throws: AgentCLIError.self) {
                    try await AgentCLIMaintenance.repair(fixture.installation, event: { _ in })
                }
            }
            #expect(getxattr(fixture.installation.binaryPath, "com.apple.quarantine", nil, 0, 0, 0) >= 0)
        }

        @Test("Changed launchers and escaped helpers fail before any command executes", arguments: [false, true])
        func changedInstallation(helper: Bool) async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let other = fixture.root.appendingPathComponent("other")
            try Fixture.writeExecutable(other)
            let replaced = helper ? fixture.installation.signedTools[1].path : fixture.installation.launcherPath
            try FileManager.default.removeItem(atPath: replaced)
            try FileManager.default.createSymbolicLink(atPath: replaced, withDestinationPath: other.path)
            let commands = Commands()
            await withDependencies { $0[AgentCLIProcessClient.self] = commands.client } operation: {
                await #expect(throws: AgentCLIError.self) {
                    try await AgentCLIMaintenance.perform(.update, installation: fixture.installation, event: { _ in })
                }
            }
            #expect(await commands.calls.isEmpty)
        }

        @Test("Custom scripts and direct version paths are not treated as managed installations")
        func customInstallation() throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            #expect(AgentCLIManagedInstallation.discover(.codex, launcherPath: fixture.installation.binaryPath, brewPrefixes: [fixture.root.path]) == nil)
            let custom = fixture.root.appendingPathComponent("codex")
            try Fixture.writeExecutable(custom)
            #expect(AgentCLIManagedInstallation.discover(.codex, launcherPath: custom.path, brewPrefixes: [fixture.root.path]) == nil)
        }

        @Test("HK host Homebrew claude-code cask checks stable cask instead of npm latest and avoids false failure")
        @MainActor
        func hkHostClaudeCodeStableCaskDoesNotFalseFail() async throws {
            let fixture = try Fixture(agent: .claudeCode, cask: "claude-code")
            defer { fixture.remove() }
            let commands = Commands()
            let payloadsByURL: [String: Data] = [
                "https://registry.npmjs.org/@anthropic-ai%2Fclaude-code/latest": Data(#"{"version":"2.1.358"}"#.utf8),
                "https://formulae.brew.sh/api/cask/claude-code.json": Data(#"{"token":"claude-code","version":"2.1.352"}"#.utf8),
                "https://formulae.brew.sh/api/cask/claude-code@latest.json": Data(#"{"token":"claude-code@latest","version":"2.1.358"}"#.utf8),
            ]
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIProcessClient.self] = commands.client
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in
                        agent == .claudeCode ? .available(path: fixture.installation.launcherPath, version: "2.1.352 (Claude Code)") : .missing
                    },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in
                        agent == .claudeCode ? fixture.installation : nil
                    },
                    maintain: { action, target, event in
                        try await withDependencies {
                            $0[AgentCLIProcessClient.self] = commands.client
                        } operation: {
                            try await AgentCLIMaintenance.perform(action, installation: target, event: event)
                        }
                    },
                    latestVersion: { agent, installation in
                        guard
                            agent == .claudeCode,
                            let source = AgentCLIClient.releaseSource(
                                for: agent,
                                installation: installation,
                                environment: [:],
                                managedSettingsDirectory: fixture.root.appendingPathComponent("managed-settings"),
                                managedPreferencesDirectory: fixture.root.appendingPathComponent("managed-prefs"),
                                userName: "testuser"
                            ),
                            let payload = payloadsByURL[source.url.absoluteString]
                        else { return "0.0.0" }
                        return try AgentCLIClient.parseLatestVersion(from: payload, format: source.format, agent: agent)
                    }
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
            }
            state.start()
            await state.waitForOperation()

            if let erroneous = state.updates.first(where: { $0.agent == .claudeCode }) {
                state.startBannerUpdate(erroneous)
                await state.waitForOperation()
            }

            #expect(state.entries[.claudeCode]?.latestVersion == "2.1.352")
            #expect(state.updates.isEmpty)
            #expect(state.bannerOutcomes[.claudeCode] == nil)
            #expect(await commands.calls.isEmpty)
        }

        @Test("Homebrew claude-code@latest cask checks latest cask feed and completes banner update with API refresh")
        @MainActor
        func homebrewClaudeCodeLatestCaskOffersAndCompletesUpdate() async throws {
            actor VersionBox {
                var installed = "2.1.356"
                func set(_ value: String) {
                    installed = value
                }
            }

            let fixture = try Fixture(agent: .claudeCode, cask: "claude-code@latest")
            defer { fixture.remove() }
            let commands = Commands()
            let versions = VersionBox()
            let updatedPackage = fixture.root.appendingPathComponent("Caskroom/claude-code@latest/2.1.358")
            let processClient = AgentCLIProcessClient(run: { executable, arguments, environment, _, _ in
                if executable == fixture.root.appendingPathComponent("bin/brew").path {
                    try FileManager.default.copyItem(at: fixture.root.appendingPathComponent("Caskroom/claude-code@latest/1"), to: updatedPackage)
                    try FileManager.default.removeItem(atPath: fixture.installation.launcherPath)
                    try FileManager.default.createSymbolicLink(
                        atPath: fixture.installation.launcherPath,
                        withDestinationPath: updatedPackage.appendingPathComponent("claude").path
                    )
                    await versions.set("2.1.358")
                }
                return await commands.run(executable, arguments, environment)
            })
            let payloadsByURL: [String: Data] = [
                "https://formulae.brew.sh/api/cask/claude-code.json": Data(#"{"token":"claude-code","version":"2.1.352"}"#.utf8),
                "https://formulae.brew.sh/api/cask/claude-code@latest.json": Data(#"{"token":"claude-code@latest","version":"2.1.358"}"#.utf8),
            ]
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIProcessClient.self] = processClient
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in
                        guard agent == .claudeCode else { return .missing }
                        let installed = await versions.installed
                        return .available(path: fixture.installation.launcherPath, version: "\(installed) (Claude Code)")
                    },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in
                        guard agent == .claudeCode else { return nil }
                        return AgentCLIManagedInstallation.discover(.claudeCode, launcherPath: fixture.installation.launcherPath, home: fixture.root, brewPrefixes: [fixture.root.path])
                    },
                    maintain: { action, target, event in
                        try await withDependencies {
                            $0[AgentCLIProcessClient.self] = processClient
                        } operation: {
                            try await AgentCLIMaintenance.perform(action, installation: target, event: event)
                        }
                    },
                    latestVersion: { agent, installation in
                        guard
                            agent == .claudeCode,
                            let source = AgentCLIClient.releaseSource(
                                for: agent,
                                installation: installation,
                                environment: [:],
                                managedSettingsDirectory: fixture.root.appendingPathComponent("managed-settings"),
                                managedPreferencesDirectory: fixture.root.appendingPathComponent("managed-prefs"),
                                userName: "testuser"
                            ),
                            let payload = payloadsByURL[source.url.absoluteString]
                        else { return "0.0.0" }
                        return try AgentCLIClient.parseLatestVersion(from: payload, format: source.format, agent: agent)
                    }
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
            }

            state.start()
            await state.waitForOperation()
            let update = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            #expect(update.installedVersion == "2.1.356")
            #expect(update.latestVersion == "2.1.358")

            state.startBannerUpdate(update)
            await state.waitForOperation()

            #expect(state.updates.isEmpty)
            #expect(state.bannerOutcomes[.claudeCode] == .succeeded(installedVersion: "2.1.358"))
            let brewCall = try #require(await commands.calls.first)
            #expect(brewCall.arguments == ["upgrade", "--cask", "claude-code@latest"])
            #expect(brewCall.environment["HOMEBREW_FORCE_API_AUTO_UPDATE"] == "1")
            #expect(brewCall.environment["HOMEBREW_API_AUTO_UPDATE_SECS"] == "0")
            #expect(brewCall.environment["HOMEBREW_API_UPDATED"] == "")
        }

        @Test("Native Claude configured for stable channel checks and updates against the stable feed")
        @MainActor
        func nativeClaudeStableChannelChecksAndUpdatesAgainstStableFeed() async throws {
            actor VersionBox {
                var installed = "2.1.350"
                func set(_ value: String) {
                    installed = value
                }
            }

            let fixture = try Fixture(agent: .claudeCode, cask: nil)
            defer { fixture.remove() }
            let claudeConfigDir = fixture.root.appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: claudeConfigDir, withIntermediateDirectories: true)
            try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: claudeConfigDir.appendingPathComponent("settings.json"))

            let commands = Commands()
            let versions = VersionBox()
            let processClient = AgentCLIProcessClient(run: { executable, arguments, environment, _, _ in
                if executable == fixture.installation.binaryPath, arguments == ["update"] {
                    await versions.set("2.1.352")
                }
                return await commands.run(executable, arguments, environment)
            })
            let payloadsByURL: [String: Data] = [
                "https://downloads.claude.ai/claude-code-releases/stable": Data("2.1.352\n".utf8),
                "https://downloads.claude.ai/claude-code-releases/latest": Data("2.1.358\n".utf8),
            ]
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIProcessClient.self] = processClient
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in
                        guard agent == .claudeCode else { return .missing }
                        let installed = await versions.installed
                        return .available(path: fixture.installation.launcherPath, version: "\(installed) (Claude Code)")
                    },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in
                        agent == .claudeCode ? fixture.installation : nil
                    },
                    maintain: { action, target, event in
                        try await withDependencies {
                            $0[AgentCLIProcessClient.self] = processClient
                        } operation: {
                            try await AgentCLIMaintenance.perform(action, installation: target, event: event)
                        }
                    },
                    latestVersion: { agent, installation in
                        guard
                            agent == .claudeCode,
                            let source = AgentCLIClient.releaseSource(
                                for: agent,
                                installation: installation,
                                environment: [:],
                                managedSettingsDirectory: fixture.root.appendingPathComponent("managed-settings"),
                                managedPreferencesDirectory: fixture.root.appendingPathComponent("managed-prefs"),
                                userName: "testuser"
                            ),
                            let payload = payloadsByURL[source.url.absoluteString]
                        else { return "0.0.0" }
                        return try AgentCLIClient.parseLatestVersion(from: payload, format: source.format, agent: agent)
                    }
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
            }

            state.start()
            await state.waitForOperation()
            let update = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            #expect(update.latestVersion == "2.1.352")

            state.startBannerUpdate(update)
            await state.waitForOperation()

            #expect(state.updates.isEmpty)
            #expect(state.bannerOutcomes[.claudeCode] == .succeeded(installedVersion: "2.1.352"))
            #expect(await commands.calls.contains { $0.executable == fixture.installation.binaryPath && $0.arguments == ["update"] })
        }

        @Test("Release source matches each managed installation channel and Claude settings overrides")
        func releaseSourceMatchesInstallationChannel() throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-release-source-\(UUID().uuidString)").resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let brewStable = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: "/opt/homebrew/bin/claude",
                binaryPath: "/opt/homebrew/Caskroom/claude-code/2.1.352/claude",
                source: .homebrew(prefix: "/opt/homebrew", cask: "claude-code")
            )
            let brewLatest = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: "/opt/homebrew/bin/claude",
                binaryPath: "/opt/homebrew/Caskroom/claude-code@latest/2.1.358/claude",
                source: .homebrew(prefix: "/opt/homebrew", cask: "claude-code@latest")
            )
            let brewCodex = AgentCLIManagedInstallation(
                agent: .codex,
                launcherPath: "/opt/homebrew/bin/codex",
                binaryPath: "/opt/homebrew/Caskroom/codex/0.180.1/bin/codex",
                source: .homebrew(prefix: "/opt/homebrew", cask: "codex")
            )
            let nativeClaude = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: root.appendingPathComponent(".local/bin/claude").path,
                binaryPath: root.appendingPathComponent(".local/share/claude/versions/2.1.352").path,
                source: .nativeClaude(home: root.path)
            )
            let nativeCodex = AgentCLIManagedInstallation(
                agent: .codex,
                launcherPath: root.appendingPathComponent(".local/bin/codex").path,
                binaryPath: root.appendingPathComponent(".codex/packages/standalone/releases/1/bin/codex").path,
                source: .nativeCodex(home: root.appendingPathComponent(".codex").path)
            )
            let nativeAntigravity = AgentCLIManagedInstallation(
                agent: .antigravity,
                launcherPath: root.appendingPathComponent(".local/bin/agy").path,
                binaryPath: root.appendingPathComponent(".local/bin/agy").path,
                source: .nativeAntigravity(home: root.path)
            )

            let managedSettingsDir = root.appendingPathComponent("managed-settings")
            let managedPrefsDir = root.appendingPathComponent("managed-prefs")
            let sourceFor: (InstallableAgentCLI, AgentCLIManagedInstallation?, [String: String]) -> AgentCLIReleaseSource? = {
                AgentCLIClient.releaseSource(
                    for: $0,
                    installation: $1,
                    environment: $2,
                    managedSettingsDirectory: managedSettingsDir,
                    managedPreferencesDirectory: managedPrefsDir,
                    userName: "testuser"
                )
            }

            #expect(try sourceFor(.claudeCode, brewStable, [:]) == .init(
                url: #require(URL(string: "https://formulae.brew.sh/api/cask/claude-code.json")),
                format: .jsonVersion
            ))
            #expect(try sourceFor(.claudeCode, brewLatest, [:]) == .init(
                url: #require(URL(string: "https://formulae.brew.sh/api/cask/claude-code@latest.json")),
                format: .jsonVersion
            ))
            #expect(try sourceFor(.codex, brewCodex, [:]) == .init(
                url: #require(URL(string: "https://formulae.brew.sh/api/cask/codex.json")),
                format: .jsonVersion
            ))
            #expect(try sourceFor(.codex, nativeCodex, [:]) == .init(
                url: #require(InstallableAgentCLI.codex.latestVersionURL),
                format: .jsonVersion
            ))
            #expect(try sourceFor(.antigravity, nativeAntigravity, [:]) == .init(
                url: #require(InstallableAgentCLI.antigravity.latestVersionURL),
                format: .jsonVersion
            ))
            #expect(try sourceFor(.claudeCode, nil, [:]) == .init(
                url: #require(InstallableAgentCLI.claudeCode.latestVersionURL),
                format: .jsonVersion
            ))

            // Native Claude defaults to latest when settings.json is absent.
            let nativeLatestURL = try #require(URL(string: "https://downloads.claude.ai/claude-code-releases/latest"))
            let nativeStableURL = try #require(URL(string: "https://downloads.claude.ai/claude-code-releases/stable"))
            #expect(sourceFor(.claudeCode, nativeClaude, [:]) == .init(
                url: nativeLatestURL,
                format: .plainText
            ))

            // Symlinked settings.json with stable channel selects the stable feed.
            let dotfilesDir = root.appendingPathComponent("dotfiles")
            let defaultConfigDir = root.appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: dotfilesDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: defaultConfigDir, withIntermediateDirectories: true)
            let realSettings = dotfilesDir.appendingPathComponent("claude-settings.json")
            try Data(#"{"autoUpdatesChannel":" STABLE "}"#.utf8).write(to: realSettings)
            try FileManager.default.createSymbolicLink(at: defaultConfigDir.appendingPathComponent("settings.json"), withDestinationURL: realSettings)
            #expect(sourceFor(.claudeCode, nativeClaude, [:]) == .init(
                url: nativeStableURL,
                format: .plainText
            ))

            // CLAUDE_CONFIG_DIR overrides ~/.claude (including tilde expansion and absolute paths).
            let customRelativeDir = root.appendingPathComponent("custom-claude")
            try FileManager.default.createDirectory(at: customRelativeDir, withIntermediateDirectories: true)
            try Data(#"{"autoUpdatesChannel":"latest"}"#.utf8).write(to: customRelativeDir.appendingPathComponent("settings.json"))
            #expect(sourceFor(
                .claudeCode,
                nativeClaude,
                ["CLAUDE_CONFIG_DIR": "~/custom-claude"]
            ) == .init(url: nativeLatestURL, format: .plainText))

            let customAbsoluteDir = root.appendingPathComponent("abs-claude")
            try FileManager.default.createDirectory(at: customAbsoluteDir, withIntermediateDirectories: true)
            try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: customAbsoluteDir.appendingPathComponent("settings.json"))
            #expect(sourceFor(
                .claudeCode,
                nativeClaude,
                ["CLAUDE_CONFIG_DIR": customAbsoluteDir.path]
            ) == .init(url: nativeStableURL, format: .plainText))

            // Malformed settings.json falls back cleanly to latest.
            try Data("{invalid json".utf8).write(to: customAbsoluteDir.appendingPathComponent("settings.json"))
            #expect(sourceFor(
                .claudeCode,
                nativeClaude,
                ["CLAUDE_CONFIG_DIR": customAbsoluteDir.path]
            ) == .init(url: nativeLatestURL, format: .plainText))
        }

        @Test("Organization managed settings override personal Claude autoUpdatesChannel across files, drop-ins, and MDM")
        func claudeManagedSettingsPrecedence() throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-managed-claude-\(UUID().uuidString)").resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let nativeClaude = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: root.appendingPathComponent(".local/bin/claude").path,
                binaryPath: root.appendingPathComponent(".local/share/claude/versions/2.1.352").path,
                source: .nativeClaude(home: root.path)
            )
            let brewLatest = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: "/opt/homebrew/bin/claude",
                binaryPath: "/opt/homebrew/Caskroom/claude-code@latest/2.1.358/claude",
                source: .homebrew(prefix: "/opt/homebrew", cask: "claude-code@latest")
            )
            let userConfigDir = root.appendingPathComponent(".claude")
            let managedSettingsDir = root.appendingPathComponent("managed-settings")
            let dropInsDir = managedSettingsDir.appendingPathComponent("managed-settings.d")
            let managedPrefsDir = root.appendingPathComponent("managed-prefs")
            let userManagedPrefsDir = managedPrefsDir.appendingPathComponent("testuser")
            try FileManager.default.createDirectory(at: userConfigDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dropInsDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: userManagedPrefsDir, withIntermediateDirectories: true)

            let writePlist: ([String: Any], URL) throws -> Void = { dict, url in
                let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
                try data.write(to: url)
            }
            let sourceFor: (AgentCLIManagedInstallation) -> AgentCLIReleaseSource? = { installation in
                AgentCLIClient.releaseSource(
                    for: .claudeCode,
                    installation: installation,
                    environment: [:],
                    managedSettingsDirectory: managedSettingsDir,
                    managedPreferencesDirectory: managedPrefsDir,
                    userName: "testuser"
                )
            }
            let stableSource = try AgentCLIReleaseSource(url: #require(URL(string: "https://downloads.claude.ai/claude-code-releases/stable")), format: .plainText)
            let latestSource = try AgentCLIReleaseSource(url: #require(URL(string: "https://downloads.claude.ai/claude-code-releases/latest")), format: .plainText)

            // 1. managed-settings.json "stable" overrides personal "latest", while Homebrew ignores autoUpdatesChannel.
            try Data(#"{"autoUpdatesChannel":"latest"}"#.utf8).write(to: userConfigDir.appendingPathComponent("settings.json"))
            try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: managedSettingsDir.appendingPathComponent("managed-settings.json"))
            #expect(sourceFor(nativeClaude) == stableSource)
            #expect(try sourceFor(brewLatest) == .init(
                url: #require(URL(string: "https://formulae.brew.sh/api/cask/claude-code@latest.json")),
                format: .jsonVersion
            ))

            // 2. managed-settings.d/*.json merges alphabetically (ignoring hidden files and non-json),
            //    and managed "latest" overrides personal "stable".
            try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: userConfigDir.appendingPathComponent("settings.json"))
            try Data(#"{"autoUpdatesChannel":"latest"}"#.utf8).write(to: dropInsDir.appendingPathComponent("20-channel.json"))
            try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: dropInsDir.appendingPathComponent(".99-hidden.json"))
            try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: dropInsDir.appendingPathComponent("99-ignored.txt"))
            #expect(sourceFor(nativeClaude) == latestSource)

            // A later drop-in without autoUpdatesChannel preserves the earlier drop-in value.
            try Data(#"{"cleanupPeriodDays":7}"#.utf8).write(to: dropInsDir.appendingPathComponent("30-other.json"))
            #expect(sourceFor(nativeClaude) == latestSource)

            // 3. MDM plist outranks managed-settings.json / drop-ins, and user MDM overrides machine MDM.
            let machinePlist = managedPrefsDir.appendingPathComponent("com.anthropic.claudecode.plist")
            let userPlist = userManagedPrefsDir.appendingPathComponent("com.anthropic.claudecode.plist")
            try writePlist(["autoUpdatesChannel": "stable"], machinePlist)
            #expect(sourceFor(nativeClaude) == stableSource)

            try writePlist(["autoUpdatesChannel": "latest"], userPlist)
            #expect(sourceFor(nativeClaude) == latestSource)

            // 4. Under default first-wins, an MDM policy key without autoUpdatesChannel skips file-based managed settings.
            try FileManager.default.removeItem(at: userPlist)
            try Data(#"{"autoUpdatesChannel":"latest"}"#.utf8).write(to: userConfigDir.appendingPathComponent("settings.json"))
            try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: dropInsDir.appendingPathComponent("20-channel.json"))
            try writePlist(["cleanupPeriodDays": 14], machinePlist)
            #expect(sourceFor(nativeClaude) == latestSource)

            // 5. With managedSourcesBehavior = "merge", MDM delegates unset keys to file-based managed settings.
            try writePlist(["cleanupPeriodDays": 14, "managedSourcesBehavior": "merge"], machinePlist)
            #expect(sourceFor(nativeClaude) == stableSource)
        }

        @Test("Latest version parser validates JSON and plain-text feeds and rejects malformed or oversized payloads")
        func parseLatestVersionValidatesJsonAndPlainTextResponses() throws {
            #expect(try AgentCLIClient.parseLatestVersion(
                from: Data(#"{"token":"claude-code","version":"2.1.352"}"#.utf8),
                format: .jsonVersion,
                agent: .claudeCode
            ) == "2.1.352")
            #expect(try AgentCLIClient.parseLatestVersion(
                from: Data("2.1.352\n".utf8),
                format: .plainText,
                agent: .claudeCode
            ) == "2.1.352")
            #expect(try AgentCLIClient.parseLatestVersion(
                from: Data("v2.1.358-beta.1".utf8),
                format: .plainText,
                agent: .claudeCode
            ) == "2.1.358")

            #expect(throws: AgentCLIError.self) {
                _ = try AgentCLIClient.parseLatestVersion(
                    from: Data("<html><title>502 Bad Gateway</title>HTTP/1.1</html>".utf8),
                    format: .plainText,
                    agent: .claudeCode
                )
            }
            #expect(throws: AgentCLIError.self) {
                _ = try AgentCLIClient.parseLatestVersion(
                    from: Data("   \n".utf8),
                    format: .plainText,
                    agent: .claudeCode
                )
            }
            #expect(throws: AgentCLIError.self) {
                _ = try AgentCLIClient.parseLatestVersion(
                    from: Data("2.1.352 unexpected".utf8),
                    format: .plainText,
                    agent: .claudeCode
                )
            }
            #expect(throws: AgentCLIError.self) {
                _ = try AgentCLIClient.parseLatestVersion(
                    from: Data([0xFF, 0xFE]),
                    format: .plainText,
                    agent: .claudeCode
                )
            }
            #expect(throws: AgentCLIError.self) {
                _ = try AgentCLIClient.parseLatestVersion(
                    from: Data(repeating: UInt8(ascii: "1"), count: 1_025),
                    format: .plainText,
                    agent: .claudeCode
                )
            }
            #expect(throws: AgentCLIError.self) {
                _ = try AgentCLIClient.parseLatestVersion(
                    from: Data(repeating: UInt8(ascii: " "), count: 1_048_577),
                    format: .jsonVersion,
                    agent: .claudeCode
                )
            }
        }
    }
#endif

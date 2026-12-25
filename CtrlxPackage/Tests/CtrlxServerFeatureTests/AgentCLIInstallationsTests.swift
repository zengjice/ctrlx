#if os(macOS)
    import CtrlxCommon
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxServerFeature

    @Suite("Native Agent CLI setup") @MainActor
    struct AgentCLIInstallationsTests {
        private actor Fixture {
            var statuses: [InstallableAgentCLI: AgentCLIAvailability] = [:]
            var installed: [InstallableAgentCLI] = []
            var adoptedCommands: [String] = []
            var failCodex = false
            var waitDuringInstall = false
            var requiresPathRepairAfterMaintenance = false
            var targets: [InstallableAgentCLI: AgentCLIManagedInstallation] = [:]
            var maintained: [AgentCLIMaintenanceAction] = []
            var latestVersions: [InstallableAgentCLI: String] = [:]
            let started = AsyncStream<Void>.makeStream()

            func inspect(_ agent: InstallableAgentCLI) -> AgentCLIAvailability {
                statuses[agent] ?? .missing
            }

            func set(_ status: AgentCLIAvailability, for agent: InstallableAgentCLI) {
                statuses[agent] = status
            }

            func adopt(_ path: String) {
                adoptedCommands.append(path)
            }

            func setTarget(_ target: AgentCLIManagedInstallation) {
                targets[target.agent] = target
            }

            func setLatest(_ version: String, for agent: InstallableAgentCLI) {
                latestVersions[agent] = version
            }

            func latestVersion(_ agent: InstallableAgentCLI) -> String {
                latestVersions[agent] ?? "0.0.0"
            }

            func target(_ agent: InstallableAgentCLI) -> AgentCLIManagedInstallation? {
                targets[agent]
            }

            func maintain(_ action: AgentCLIMaintenanceAction, target: AgentCLIManagedInstallation, event: @Sendable (AgentCLIInstallEvent) async -> Void) async throws {
                maintained.append(action)
                await event(.phase("Verifying official signatures"))
                await event(.output("Maintenance output\n"))
                started.continuation.yield(())
                if waitDuringInstall {
                    try await Task.sleep(for: .seconds(60))
                }
                statuses[target.agent] = .available(path: target.launcherPath, version: "updated", requiresPathRepair: requiresPathRepairAfterMaintenance)
            }

            func configure(failCodex: Bool = false, wait: Bool = false, requiresPathRepairAfterMaintenance: Bool = false) {
                self.failCodex = failCodex
                waitDuringInstall = wait
                self.requiresPathRepairAfterMaintenance = requiresPathRepairAfterMaintenance
            }

            func install(_ agent: InstallableAgentCLI, event: @Sendable (AgentCLIInstallEvent) async -> Void) async throws {
                installed.append(agent)
                await event(.phase("Running official installer"))
                await event(.output("Real installer output\n"))
                started.continuation.yield(())
                if waitDuringInstall {
                    try await Task.sleep(for: .seconds(60))
                }
                if agent == .codex, failCodex {
                    throw AgentCLIError(message: "fixture download failed")
                }
                statuses[agent] = .available(path: agent.nativePath(), version: "1.2.3")
            }
        }

        private func make(
            _ fixture: Fixture,
            preferences: PreferencesService = .inMemory(),
            now: @escaping () -> Date = { Date() }
        ) -> AgentCLIInstallations {
            withDependencies {
                $0[PreferencesService.self] = preferences
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in await fixture.inspect(agent) },
                    install: { agent, event in try await fixture.install(agent, event: event) },
                    managedInstallation: { agent, _ in await fixture.target(agent) },
                    maintain: { action, target, event in try await fixture.maintain(action, target: target, event: event) },
                    latestVersion: { agent, _ in await fixture.latestVersion(agent) }
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: AgentUpdateReminderStore(channel: .cli, preferences: preferences, now: now),
                    command: { $0.command },
                    useInstalledCommand: { _, path, _ in await fixture.adopt(path) }
                )
            }
        }

        @Test("Startup only detects; prompt waits for activation, is consumed once, and never installs without a click")
        func startupConsent() async {
            let fixture = Fixture()
            let state = make(fixture)
            state.start()
            await state.waitForOperation()
            #expect(state.missing.count == InstallableAgentCLI.allCases.count)
            #expect(!state.consumeStartupPrompt(isActive: false))
            #expect(state.consumeStartupPrompt(isActive: true))
            #expect(!state.consumeStartupPrompt(isActive: true))
            state.start()
            await state.waitForOperation()
            #expect(!state.startupPromptPending)
            #expect(await fixture.installed.isEmpty)
        }

        @Test("Opting out persists, without disabling manual installation")
        func reminder() async {
            let preferences = PreferencesService.inMemory()
            let fixture = Fixture()
            let first = make(fixture, preferences: preferences)
            first.remindAtStartup = false
            let state = make(fixture, preferences: preferences)
            state.start()
            await state.waitForOperation()
            #expect(!state.consumeStartupPrompt(isActive: true))
            state.install([.codex])
            await state.waitForOperation()
            #expect(await fixture.installed == [.codex])
        }

        @Test("Existing or broken CLIs never enter the installer")
        func installedAndBroken() async {
            let fixture = Fixture()
            await fixture.set(.available(path: "/existing/codex", version: "old but working"), for: .codex)
            await fixture.set(.unavailable("custom command failed"), for: .claudeCode)
            await fixture.set(.available(path: "/existing/agy", version: "1.5.26"), for: .antigravity)
            let state = make(fixture)
            state.start()
            await state.waitForOperation()
            state.install(Set(InstallableAgentCLI.allCases))
            await state.waitForOperation()
            #expect(state.missing.isEmpty)
            #expect(!state.startupPromptPending)
            #expect(await fixture.installed.isEmpty)
        }

        @Test("Version checks hide a dismissed update until expiry, then surface a newer release")
        func updateNotification() async throws {
            let fixture = Fixture()
            await fixture.set(.available(path: "/existing/codex", version: "codex-cli 1.0.0"), for: .codex)
            await fixture.setLatest("1.1.0", for: .codex)
            let start = Date(timeIntervalSinceReferenceDate: 5_000_000)
            var now = start
            let state = make(fixture, now: { now })
            state.start()
            await state.waitForOperation()

            let update = try #require(state.updates.first)
            #expect(update.agent == .codex)
            #expect(update.installedVersion == "1.0.0")
            #expect(update.latestVersion == "1.1.0")

            state.dismiss(update)
            #expect(state.updates.isEmpty)

            now = start.addingTimeInterval(TimeInterval(AgentUpdateReminderInterval.oneDay.rawValue))
            #expect(state.updates.first?.latestVersion == "1.1.0")

            await fixture.setLatest("1.2.0", for: .codex)
            state.refresh(.codex)
            await state.waitForOperation()
            #expect(state.updates.first?.latestVersion == "1.2.0")
        }

        @Test("CLI output and release versions use their numeric version only")
        func parsesVersions() {
            #expect(AgentCLIVersion.number(in: "codex-cli 0.163.0") == "0.163.0")
            #expect(AgentCLIVersion.number(in: "2.1.308 (Claude Code)") == "2.1.308")
            #expect(AgentCLIVersion.isNewer("2.1.309", than: "2.1.308"))
            #expect(!AgentCLIVersion.isNewer("2.1.308", than: "2.1.308"))
            #expect(!AgentCLIVersion.isNewer("1.0.0", than: "2.1.308"))
        }

        @Test("Settings surface operation failures and version-check errors")
        func updateErrors() {
            var entry = AgentCLIInstallation()
            entry.error = "Official signature verification failed."
            entry.updateCheckError = "Could not read npm release metadata."
            #expect(entry.updateErrorMessages == [
                "Official signature verification failed.",
                "Could not read npm release metadata.",
            ])

            entry.updateCheckError = entry.error
            #expect(entry.updateErrorMessages == ["Official signature verification failed."])
        }

        @Test("Startup and manual checks preserve bare commands already resolved through PATH", arguments: InstallableAgentCLI.allCases)
        func preservesPathCommand(agent: InstallableAgentCLI) async {
            let fixture = Fixture()
            await fixture.set(.available(path: agent.nativePath(), version: "1.2.3"), for: agent)
            let state = make(fixture)
            state.start()
            await state.waitForOperation()
            state.refresh()
            await state.waitForOperation()
            #expect(await fixture.adoptedCommands.isEmpty)
            #expect(state.commandRevision == 0)
            #expect(await fixture.installed.isEmpty)
        }

        @Test("Known fallback launchers outside PATH are adopted without reinstalling", arguments: InstallableAgentCLI.allCases)
        func repairsMissingPath(agent: InstallableAgentCLI) async {
            let fixture = Fixture()
            await fixture.set(.available(path: agent.nativePath(), version: "1.2.3", requiresPathRepair: true), for: agent)
            let state = make(fixture)
            state.start()
            await state.waitForOperation()
            #expect(await fixture.adoptedCommands == [agent.nativePath()])
            #expect(state.commandRevision == 1)
            #expect(state.entries[agent]?.error == nil)
            #expect(await fixture.installed.isEmpty)
        }

        @Test("An error in the first installer does not block the second or erase logs")
        func failureAndRetry() async {
            let fixture = Fixture()
            await fixture.configure(failCodex: true)
            let state = make(fixture)
            state.start()
            await state.waitForOperation()
            state.install(Set(InstallableAgentCLI.allCases))
            await state.waitForOperation()
            #expect(await fixture.installed == InstallableAgentCLI.allCases)
            #expect(state.entries[.codex]?.error == "fixture download failed")
            #expect(state.entries[.codex]?.log.contains("Real installer output") == true)
            #expect(state.entries[.claudeCode]?.availability == .available(path: InstallableAgentCLI.claudeCode.nativePath(), version: "1.2.3"))
            await fixture.configure()
            state.install([.codex])
            await state.waitForOperation()
            #expect(state.entries[.codex]?.error == nil)
            #expect(state.missing.isEmpty)
        }

        @Test("Concurrent clicks share a job, logs arrive before completion, cancel stops the queue")
        func cancellation() async {
            let fixture = Fixture()
            await fixture.configure(wait: true)
            let state = make(fixture)
            state.start()
            await state.waitForOperation()
            state.install(Set(InstallableAgentCLI.allCases))
            var events = fixture.started.stream.makeAsyncIterator()
            _ = await events.next()
            #expect(state.isPerformingOperation)
            #expect(state.entries[.codex]?.log.isEmpty == false)
            state.install([.claudeCode])
            state.refresh()
            state.cancel()
            await state.waitForOperation()
            #expect(!state.isBusy)
            #expect(await fixture.installed == [.codex])
            #expect(state.entries[.codex]?.error?.contains("cancelled") == true)
        }

        @Test("Native paths preserve other settings and do not overwrite a command edited during installation")
        func commandSettings() throws {
            let original = Data(#"{"command_path":"codex","auto_run":false,"future_field":{"value":42}}"#.utf8)
            let data = try AgentCLICommandSettings.adopting("/native/bin/codex", expectedCommand: "codex", agent: .codex, data: original)
            let decoded = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(decoded["command_path"] as? String == "/native/bin/codex")
            #expect(decoded["auto_run"] as? Bool == false)
            #expect((decoded["future_field"] as? [String: Int])?["value"] == 42)
            #expect(throws: AgentCLIError.self) {
                try AgentCLICommandSettings.adopting("/new/codex", expectedCommand: "codex", agent: .codex, data: data)
            }
            #expect(throws: AgentCLIError.self) {
                try AgentCLICommandSettings.adopting("/new/codex", expectedCommand: "codex", agent: .codex, data: Data("[]".utf8))
            }
        }

        @Test("Recheck immediately before installing preserves an installation made outside CtrlX")
        func installedElsewhere() async {
            let fixture = Fixture()
            let state = make(fixture)
            state.start()
            await state.waitForOperation()
            await fixture.set(.available(path: "/brew/codex", version: "1"), for: .codex)
            state.install([.codex])
            await state.waitForOperation()
            #expect(await fixture.installed.isEmpty)
        }

        private var managedCodex: AgentCLIManagedInstallation {
            .init(agent: .codex, launcherPath: "/brew/bin/codex", binaryPath: "/brew/Caskroom/codex/1/bin/codex", source: .homebrew(prefix: "/brew", cask: "codex"))
        }

        @Test("Explicit update and repair keep working command names and recheck the version", arguments: [AgentCLIMaintenanceAction.update, .repair])
        func maintenance(action: AgentCLIMaintenanceAction) async {
            let fixture = Fixture()
            await fixture.set(.available(path: managedCodex.launcherPath, version: "old"), for: .codex)
            await fixture.setTarget(managedCodex)
            let state = make(fixture)
            state.start()
            await state.waitForOperation()
            #expect(await fixture.maintained.isEmpty)
            state.maintain(.codex, action: action)
            await state.waitForOperation()
            #expect(await fixture.maintained == [action])
            #expect(await fixture.adoptedCommands.isEmpty)
            #expect(state.commandRevision == 0)
            #expect(state.entries[.codex]?.availability == .available(path: managedCodex.launcherPath, version: "updated"))
            #expect(state.entries[.codex]?.log.contains("Maintenance output") == true)
        }

        @Test("A broken executable can be repaired without installing a second copy")
        func repairBroken() async {
            let fixture = Fixture()
            await fixture.set(.unavailable("launch blocked"), for: .codex)
            await fixture.setTarget(managedCodex)
            let state = make(fixture)
            state.start()
            await state.waitForOperation()
            state.maintain(.codex, action: .repair)
            await state.waitForOperation()
            #expect(await fixture.maintained == [.repair])
            #expect(await fixture.installed.isEmpty)
            #expect(state.entries[.codex]?.error == nil)
        }

        @Test("Maintenance adopts a previously broken fallback launcher without requiring Check Again", arguments: InstallableAgentCLI.allCases, [AgentCLIMaintenanceAction.update, .repair])
        func maintenanceRepairsMissingPath(agent: InstallableAgentCLI, action: AgentCLIMaintenanceAction) async {
            let fixture = Fixture()
            let target = AgentCLIManagedInstallation(
                agent: agent, launcherPath: agent.nativePath(), binaryPath: "/native/version/\(agent.command)",
                source: agent == .codex ? .nativeCodex(home: "/native") : agent == .claudeCode ? .nativeClaude(home: "/native") : .nativeAntigravity(home: "/native")
            )
            await fixture.set(.unavailable("launch blocked"), for: agent)
            await fixture.setTarget(target)
            await fixture.configure(requiresPathRepairAfterMaintenance: true)
            let state = make(fixture)
            state.start()
            await state.waitForOperation()
            #expect(await fixture.adoptedCommands.isEmpty)
            #expect(state.commandRevision == 0)

            state.maintain(agent, action: action)
            await state.waitForOperation()

            #expect(await fixture.maintained == [action])
            #expect(await fixture.adoptedCommands == [target.launcherPath])
            #expect(state.commandRevision == 1)
            #expect(state.entries[agent]?.availability == .available(path: target.launcherPath, version: "updated", requiresPathRepair: true))
            #expect(state.entries[agent]?.error == nil)
            #expect(await fixture.installed.isEmpty)
        }

        @Test("A changed installation is not updated using a stale setup row")
        func changedTarget() async {
            let fixture = Fixture()
            await fixture.setTarget(managedCodex)
            let state = make(fixture)
            state.start()
            await state.waitForOperation()
            await fixture.setTarget(.init(agent: .codex, launcherPath: "/other/codex", binaryPath: "/other/version/codex", source: .nativeCodex(home: "/other")))
            state.maintain(.codex, action: .update)
            await state.waitForOperation()
            #expect(await fixture.maintained.isEmpty)
            #expect(state.entries[.codex]?.error?.contains("changed") == true)
        }

        @Test("Same-agent maintenance serializes overlapping clicks and supports cancellation")
        func cancelMaintenance() async {
            let fixture = Fixture()
            await fixture.setTarget(managedCodex)
            await fixture.configure(wait: true)
            let state = make(fixture)
            state.start()
            await state.waitForOperation()
            state.maintain(.codex, action: .update)
            var iterator = fixture.started.stream.makeAsyncIterator()
            _ = await iterator.next()
            state.maintain(.codex, action: .repair)
            state.refresh(.codex)
            state.cancel()
            await state.waitForOperation()
            #expect(await fixture.maintained == [.update])
            #expect(await fixture.installed.isEmpty)
            #expect(!state.isBusy)
            #expect(state.entries[.codex]?.error?.contains("cancelled") == true)
        }

        @Test("CLI banner display name never duplicates CLI suffix")
        func cliDisplayNames() {
            #expect(InstallableAgentCLI.codex.cliDisplayName == "Codex CLI")
            #expect(InstallableAgentCLI.claudeCode.cliDisplayName == "Claude Code CLI")
            #expect(InstallableAgentCLI.antigravity.cliDisplayName == "Antigravity CLI")
        }

        private actor ParallelMaintenanceGate {
            var active: Set<InstallableAgentCLI> = []
            var maxConcurrent = 0
            var activeHomebrew = 0
            var maxConcurrentHomebrew = 0
            var failAgents: Set<InstallableAgentCLI> = []
            var unchangedAgents: Set<InstallableAgentCLI> = []
            var holdAgents: Set<InstallableAgentCLI> = []
            var releases: [InstallableAgentCLI: CheckedContinuation<Void, Error>] = [:]
            var enteredOrder: [InstallableAgentCLI] = []
            var statuses: [InstallableAgentCLI: AgentCLIAvailability] = [:]
            var targets: [InstallableAgentCLI: AgentCLIManagedInstallation] = [:]
            var latestVersions: [InstallableAgentCLI: String] = [:]

            func setup(
                agent: InstallableAgentCLI,
                installedVersion: String,
                latestVersion: String,
                target: AgentCLIManagedInstallation
            ) {
                statuses[agent] = .available(path: target.launcherPath, version: installedVersion)
                targets[agent] = target
                latestVersions[agent] = latestVersion
            }

            func configure(
                hold: Set<InstallableAgentCLI> = [],
                fail: Set<InstallableAgentCLI> = [],
                unchanged: Set<InstallableAgentCLI> = []
            ) {
                holdAgents = hold
                failAgents = fail
                unchangedAgents = unchanged
            }

            func inspect(_ agent: InstallableAgentCLI) -> AgentCLIAvailability {
                statuses[agent] ?? .missing
            }

            func target(_ agent: InstallableAgentCLI) -> AgentCLIManagedInstallation? {
                targets[agent]
            }

            func latest(_ agent: InstallableAgentCLI) -> String {
                latestVersions[agent] ?? "0.0.0"
            }

            func release(_ agent: InstallableAgentCLI) {
                holdAgents.remove(agent)
                releases.removeValue(forKey: agent)?.resume()
            }

            func releaseAll() {
                holdAgents.removeAll()
                let pending = releases
                releases.removeAll()
                for continuation in pending.values {
                    continuation.resume()
                }
            }

            func isActive(_ agent: InstallableAgentCLI) -> Bool {
                active.contains(agent)
            }

            func maintain(
                _ target: AgentCLIManagedInstallation,
                event: @Sendable (AgentCLIInstallEvent) async -> Void
            ) async throws {
                let agent = target.agent
                active.insert(agent)
                enteredOrder.append(agent)
                maxConcurrent = max(maxConcurrent, active.count)
                let isHomebrew = if case .homebrew = target.source {
                    true
                } else {
                    false
                }
                if isHomebrew {
                    activeHomebrew += 1
                    maxConcurrentHomebrew = max(maxConcurrentHomebrew, activeHomebrew)
                }
                defer {
                    active.remove(agent)
                    if isHomebrew {
                        activeHomebrew -= 1
                    }
                }
                await event(.phase("Updating \(agent.name)"))
                if holdAgents.contains(agent) {
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                            if Task.isCancelled {
                                continuation.resume(throwing: CancellationError())
                                return
                            }
                            if !holdAgents.contains(agent) {
                                continuation.resume()
                                return
                            }
                            releases[agent] = continuation
                        }
                    } onCancel: {
                        Task { await self.cancelHeld(agent) }
                    }
                }
                if failAgents.contains(agent) {
                    throw AgentCLIError(message: "\(agent.id) download failed")
                }
                if !unchangedAgents.contains(agent), let latest = latestVersions[agent] {
                    statuses[agent] = .available(path: target.launcherPath, version: latest)
                }
            }

            private func cancelHeld(_ agent: InstallableAgentCLI) {
                releases.removeValue(forKey: agent)?.resume(throwing: CancellationError())
            }
        }

        private func makeParallel(
            _ gate: ParallelMaintenanceGate,
            coordinator: AgentMaintenanceCoordinator = AgentMaintenanceCoordinator(),
            preferences: PreferencesService = .inMemory()
        ) -> AgentCLIInstallations {
            withDependencies {
                $0[PreferencesService.self] = preferences
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in await gate.inspect(agent) },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in await gate.target(agent) },
                    maintain: { _, target, event in try await gate.maintain(target, event: event) },
                    latestVersion: { agent, _ in await gate.latest(agent) }
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: AgentUpdateReminderStore(channel: .cli, preferences: preferences),
                    coordinator: coordinator,
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
            }
        }

        private func nativeTarget(_ agent: InstallableAgentCLI) -> AgentCLIManagedInstallation {
            let source: AgentCLIManagedInstallation.Source = switch agent {
            case .codex: .nativeCodex(home: "/native/codex")
            case .claudeCode: .nativeClaude(home: "/native/claude")
            case .antigravity: .nativeAntigravity(home: "/native/agy")
            }
            return .init(agent: agent, launcherPath: agent.nativePath(), binaryPath: "/native/bin/\(agent.command)", source: source)
        }

        @Test("Clicking Update across multiple native CLIs runs all upgrades in parallel in the background")
        func parallelBannerCLIUpdates() async throws {
            let gate = ParallelMaintenanceGate()
            for agent in InstallableAgentCLI.allCases {
                await gate.setup(agent: agent, installedVersion: "1.0.0", latestVersion: "1.1.0", target: nativeTarget(agent))
            }
            await gate.configure(hold: Set(InstallableAgentCLI.allCases))
            let state = makeParallel(gate)
            state.start()
            await state.waitForOperation()
            #expect(state.updates.count == 3)

            // Clicking Update on the first pending banner immediately surfaces the next one.
            let first = try #require(state.updates.first)
            state.startBannerUpdate(first)
            #expect(state.updates.count == 2)
            #expect(!state.updates.contains(where: { $0.agent == first.agent }))

            let second = try #require(state.updates.first)
            state.startBannerUpdate(second)
            #expect(state.updates.count == 1)

            let third = try #require(state.updates.first)
            state.startBannerUpdate(third)
            #expect(state.updates.isEmpty)
            #expect(state.activeUpdates.count == 3)

            for _ in 0..<100 where await gate.active.count < 3 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await gate.maxConcurrent == 3)

            await gate.releaseAll()
            await state.waitForOperation()

            #expect(!state.isBusy)
            #expect(state.activeUpdates.isEmpty)
            #expect(state.updates.isEmpty)
            #expect(state.bannerOutcomeItems.count == 3)
            for item in state.bannerOutcomeItems {
                #expect(item.outcome == .succeeded(installedVersion: "1.1.0"))
            }
            state.dismissSucceededBannerOutcomes()
            #expect(state.bannerOutcomeItems.isEmpty)
        }

        @Test("Same-prefix Homebrew CLI updates serialize while native CLI updates run in parallel")
        func homebrewUpdatesSerializeWhileNativeRunsInParallel() async throws {
            let gate = ParallelMaintenanceGate()
            let brewCodex = AgentCLIManagedInstallation(
                agent: .codex, launcherPath: "/opt/homebrew/bin/codex",
                binaryPath: "/opt/homebrew/Caskroom/codex/1/bin/codex",
                source: .homebrew(prefix: "/opt/homebrew", cask: "codex")
            )
            let brewClaude = AgentCLIManagedInstallation(
                agent: .claudeCode, launcherPath: "/opt/homebrew/bin/claude",
                binaryPath: "/opt/homebrew/Caskroom/claude-code/1/claude",
                source: .homebrew(prefix: "/opt/homebrew", cask: "claude-code")
            )
            await gate.setup(agent: .codex, installedVersion: "1.0.0", latestVersion: "1.1.0", target: brewCodex)
            await gate.setup(agent: .claudeCode, installedVersion: "2.0.0", latestVersion: "2.1.0", target: brewClaude)
            await gate.setup(agent: .antigravity, installedVersion: "1.6.1", latestVersion: "1.6.2", target: nativeTarget(.antigravity))
            await gate.configure(hold: [.codex, .antigravity])

            let state = makeParallel(gate)
            state.start()
            await state.waitForOperation()

            let codexUpdate = try #require(state.updates.first(where: { $0.agent == .codex }))
            state.startBannerUpdate(codexUpdate)
            for _ in 0..<100 where await !gate.isActive(.codex) {
                try await Task.sleep(for: .milliseconds(10))
            }

            let claudeUpdate = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            let agyUpdate = try #require(state.updates.first(where: { $0.agent == .antigravity }))
            state.startBannerUpdate(claudeUpdate)
            state.startBannerUpdate(agyUpdate)

            for _ in 0..<100 {
                if await gate.isActive(.antigravity), state.entries[.claudeCode]?.phase == "Waiting for Homebrew" {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await gate.isActive(.codex))
            #expect(await gate.isActive(.antigravity))
            #expect(await !gate.isActive(.claudeCode))
            #expect(state.entries[.claudeCode]?.phase == "Waiting for Homebrew")

            await gate.releaseAll()
            await state.waitForOperation()

            #expect(await gate.maxConcurrentHomebrew == 1)
            #expect(await gate.maxConcurrent >= 2)
            #expect(state.updates.isEmpty)
            #expect(state.bannerOutcomeItems.count == 3)
            for item in state.bannerOutcomeItems {
                if case .succeeded = item.outcome {
                    continue
                }
                Issue.record("Expected succeeded outcome for \(item.agent), got \(item.outcome)")
            }
        }

        @Test("Banner failures support retry, dismissal, unchanged-version detection, and update-only cancellation")
        func bannerFailureRetryAndCancelUpdates() async throws {
            let gate = ParallelMaintenanceGate()
            await gate.setup(agent: .codex, installedVersion: "1.0.0", latestVersion: "1.1.0", target: nativeTarget(.codex))
            await gate.setup(agent: .claudeCode, installedVersion: "2.0.0", latestVersion: "2.1.0", target: nativeTarget(.claudeCode))
            await gate.setup(agent: .antigravity, installedVersion: "1.6.1", latestVersion: "1.6.2", target: nativeTarget(.antigravity))
            await gate.configure(fail: [.codex], unchanged: [.claudeCode])

            let state = makeParallel(gate)
            state.start()
            await state.waitForOperation()

            let codexUpdate = try #require(state.updates.first(where: { $0.agent == .codex }))
            let claudeUpdate = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            let agyUpdate = try #require(state.updates.first(where: { $0.agent == .antigravity }))
            state.startBannerUpdate(codexUpdate)
            state.startBannerUpdate(claudeUpdate)
            state.startBannerUpdate(agyUpdate)
            await state.waitForOperation()

            #expect(state.bannerOutcomes[.antigravity] == .succeeded(installedVersion: "1.6.2"))
            if case let .failed(version, message) = state.bannerOutcomes[.codex] {
                #expect(version == "1.1.0")
                #expect(message.contains("download failed"))
            } else {
                Issue.record("Expected failed outcome for codex")
            }
            if case let .failed(version, message) = state.bannerOutcomes[.claudeCode] {
                #expect(version == "2.1.0")
                #expect(message.contains("still on v2.0.0"))
            } else {
                Issue.record("Expected unchanged-version failure for claude-code")
            }

            // Dismissing a failed outcome suppresses re-prompting that version.
            state.dismissBannerOutcome(.claudeCode)
            #expect(state.bannerOutcomes[.claudeCode] == nil)
            #expect(!state.updates.contains(where: { $0.agent == .claudeCode }))

            // Retrying a failed banner update clears the failure and succeeds once fixed.
            await gate.configure()
            state.retryBannerUpdate(.codex)
            await state.waitForOperation()
            #expect(state.bannerOutcomes[.codex] == .succeeded(installedVersion: "1.1.0"))

            // cancelUpdates() cancels only active .update operations, leaving independent .repair untouched.
            await gate.setup(agent: .codex, installedVersion: "1.1.0", latestVersion: "1.2.0", target: nativeTarget(.codex))
            state.refresh(.codex)
            await state.waitForOperation()
            await gate.configure(hold: [.codex, .antigravity])
            let nextCodex = try #require(state.updates.first(where: { $0.agent == .codex }))
            state.startBannerUpdate(nextCodex)
            state.maintain(.antigravity, action: .repair)
            for _ in 0..<100 {
                if await gate.isActive(.codex), await gate.isActive(.antigravity) {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            state.cancelUpdates()
            for _ in 0..<100 where state.isBusy(.codex) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!state.isBusy(.codex))
            #expect(state.isBusy(.antigravity))
            await gate.release(.antigravity)
            await state.waitForOperation()
            #expect(state.entries[.antigravity]?.error == nil)
        }

        @Test("Banner retry preserves original target version and rejects unparseable installed versions")
        func retryPreservesTargetVersionAndRejectsUnparseableInstalledVersion() async throws {
            actor RetryGate {
                var status: AgentCLIAvailability = .available(path: "/native/bin/codex", version: "codex-cli 1.0.0")
                var target: AgentCLIManagedInstallation?
                var latest = "1.1.0"
                var attempt = 0
                var postFailureStatus: AgentCLIAvailability = .unavailable("temporary --version error")
                var retryResultStatus: AgentCLIAvailability = .available(path: "/native/bin/codex", version: "codex-cli 1.0.0")

                func setTarget(_ value: AgentCLIManagedInstallation) {
                    target = value
                }

                func setRetryResult(_ value: AgentCLIAvailability) {
                    retryResultStatus = value
                }

                func inspect() -> AgentCLIAvailability {
                    status
                }

                func managed() -> AgentCLIManagedInstallation? {
                    target
                }

                func latestVersion() -> String {
                    latest
                }

                func maintain() throws {
                    attempt += 1
                    if attempt == 1 {
                        status = postFailureStatus
                        throw AgentCLIError(message: "temporary installer failure")
                    }
                    status = retryResultStatus
                }
            }

            let gate = RetryGate()
            await gate.setTarget(nativeTarget(.codex))
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in agent == .codex ? await gate.inspect() : .missing },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .codex ? await gate.managed() : nil },
                    maintain: { _, _, _ in try await gate.maintain() },
                    latestVersion: { agent, _ in agent == .codex ? await gate.latestVersion() : "0.0.0" }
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

            let update = try #require(state.updates.first(where: { $0.agent == .codex }))
            #expect(update.latestVersion == "1.1.0")

            // 1. First attempt fails and post-failure check temporarily clears latestVersion.
            state.startBannerUpdate(update)
            await state.waitForOperation()
            #expect(state.entries[.codex]?.latestVersion == nil)
            #expect(state.entries[.codex]?.managedInstallation != nil)
            if case let .failed(version, _) = state.bannerOutcomes[.codex] {
                #expect(version == "1.1.0")
            } else {
                Issue.record("Expected failed banner outcome preserving target 1.1.0")
            }

            // 2. Retrying when the CLI still reports 1.0.0 must NOT mark succeeded.
            state.retryBannerUpdate(.codex)
            await state.waitForOperation()
            if case let .failed(version, message) = state.bannerOutcomes[.codex] {
                #expect(version == "1.1.0")
                #expect(message.contains("still on v1.0.0"))
            } else {
                Issue.record("Expected failed outcome when retry remains on 1.0.0, got \(String(describing: state.bannerOutcomes[.codex]))")
            }

            // 3. Retrying when inspect reports an unparseable version string must NOT mark succeeded.
            await gate.setRetryResult(.available(path: "/native/bin/codex", version: "codex-cli (unknown)"))
            state.retryBannerUpdate(.codex)
            await state.waitForOperation()
            if case let .failed(version, message) = state.bannerOutcomes[.codex] {
                #expect(version == "1.1.0")
                #expect(message.contains("could not be verified"))
            } else {
                Issue.record("Expected unverified failure for unparseable version, got \(String(describing: state.bannerOutcomes[.codex]))")
            }

            // 4. Retrying once the CLI actually upgrades to 1.1.0 succeeds cleanly.
            await gate.setRetryResult(.available(path: "/native/bin/codex", version: "codex-cli 1.1.0"))
            state.retryBannerUpdate(.codex)
            await state.waitForOperation()
            #expect(state.bannerOutcomes[.codex] == .succeeded(installedVersion: "1.1.0"))
        }

        @Test("Finishing an earlier install batch does not clear state of an active retry for a previously failed agent")
        func oldInstallBatchCompletionPreservesRetriedAgentState() async throws {
            actor BatchInstallGate {
                var statuses: [InstallableAgentCLI: AgentCLIAvailability] = [
                    .codex: .missing,
                    .claudeCode: .missing,
                    .antigravity: .available(path: "/native/agy", version: "1.6.2"),
                ]
                var codexAttempts = 0
                var active: Set<InstallableAgentCLI> = []
                var continuations: [InstallableAgentCLI: CheckedContinuation<Void, Never>] = [:]

                func inspect(_ agent: InstallableAgentCLI) -> AgentCLIAvailability {
                    statuses[agent] ?? .missing
                }

                func isActive(_ agent: InstallableAgentCLI) -> Bool {
                    active.contains(agent)
                }

                func release(_ agent: InstallableAgentCLI) {
                    continuations.removeValue(forKey: agent)?.resume()
                }

                func install(_ agent: InstallableAgentCLI, event: @Sendable (AgentCLIInstallEvent) async -> Void) async throws {
                    if agent == .codex {
                        codexAttempts += 1
                        if codexAttempts == 1 {
                            throw AgentCLIError(message: "first attempt failed")
                        }
                    }
                    active.insert(agent)
                    defer { active.remove(agent) }
                    await event(.phase("Running official installer"))
                    await withCheckedContinuation { continuations[agent] = $0 }
                    statuses[agent] = .available(path: agent.nativePath(), version: "1.2.3")
                }
            }

            let gate = BatchInstallGate()
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in await gate.inspect(agent) },
                    install: { agent, event in try await gate.install(agent, event: event) },
                    managedInstallation: { _, _ in nil },
                    maintain: { _, _, _ in },
                    latestVersion: { _, _ in "0.0.0" }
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

            // Batch 1 installs [codex, claudeCode]: codex fails immediately, claudeCode holds.
            state.install([.codex, .claudeCode])
            for _ in 0..<100 {
                if !state.isBusy(.codex), await gate.isActive(.claudeCode) {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!state.isBusy(.codex))
            #expect(state.entries[.codex]?.error == "first attempt failed")
            #expect(state.isBusy(.claudeCode))

            // Batch 2 retries codex while Batch 1 is still finishing claudeCode.
            state.install([.codex])
            for _ in 0..<100 {
                if await gate.isActive(.codex), state.entries[.codex]?.phase == "Running official installer" {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(state.isBusy(.codex))
            #expect(state.isPerformingOperation)

            // Let Batch 1 finish claudeCode and run its defer block.
            await gate.release(.claudeCode)
            for _ in 0..<100 where state.isBusy(.claudeCode) {
                try await Task.sleep(for: .milliseconds(10))
            }

            // Batch 2 for codex MUST still report busy, performing operation, phase, and startedAt.
            #expect(await gate.isActive(.codex))
            #expect(state.isBusy(.codex))
            #expect(state.isPerformingOperation)
            #expect(state.entries[.codex]?.phase == "Running official installer")
            #expect(state.entries[.codex]?.startedAt != nil)

            await gate.release(.codex)
            await state.waitForOperation()
            #expect(!state.isBusy)
            #expect(state.entries[.codex]?.error == nil)
            #expect(state.entries[.codex]?.availability == .available(path: InstallableAgentCLI.codex.nativePath(), version: "1.2.3"))
        }

        @Test("Post-update check refreshes channel latest when a CLI switches release channels mid-flight")
        func postUpdateRechecksChannelLatestWhenChannelChangedMidFlight() async throws {
            actor ChannelSwitchGate {
                var installedVersion = "2.1.350"
                var channelLatest = "2.1.358"
                var receivedInstallations: [AgentCLIManagedInstallation?] = []

                func inspect() -> AgentCLIAvailability {
                    .available(path: InstallableAgentCLI.claudeCode.nativePath(), version: "\(installedVersion) (Claude Code)")
                }

                func latestVersion(for installation: AgentCLIManagedInstallation?) -> String {
                    receivedInstallations.append(installation)
                    return channelLatest
                }

                func switchToStableAndUpdate() {
                    channelLatest = "2.1.352"
                    installedVersion = "2.1.352"
                }
            }

            let target = nativeTarget(.claudeCode)
            let gate = ChannelSwitchGate()
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in agent == .claudeCode ? await gate.inspect() : .missing },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? target : nil },
                    maintain: { _, _, _ in await gate.switchToStableAndUpdate() },
                    latestVersion: { agent, installation in
                        agent == .claudeCode ? await gate.latestVersion(for: installation) : "0.0.0"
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
            #expect(update.latestVersion == "2.1.358")

            state.startBannerUpdate(update)
            await state.waitForOperation()

            #expect(state.entries[.claudeCode]?.latestVersion == "2.1.352")
            #expect(state.updates.isEmpty)
            #expect(state.bannerOutcomes[.claudeCode] == .succeeded(installedVersion: "2.1.352"))
            let installations = await gate.receivedInstallations
            #expect(installations == [target, target])
        }

        @Test("Cancelling during post-update version recheck reports cancellation instead of a stale version failure")
        func cancelDuringPostUpdateRecheckReportsCancellation() async throws {
            actor SlowRecheckGate {
                var latestCalls = 0
                var enteredRecheck = false
                var continuation: CheckedContinuation<String, Error>?

                func latestVersion() async throws -> String {
                    latestCalls += 1
                    if latestCalls == 1 {
                        return "2.1.358"
                    }
                    enteredRecheck = true
                    return try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { continuation in
                            if Task.isCancelled {
                                continuation.resume(throwing: CancellationError())
                                return
                            }
                            self.continuation = continuation
                        }
                    } onCancel: {
                        Task { await self.cancelPending() }
                    }
                }

                private func cancelPending() {
                    continuation?.resume(throwing: CancellationError())
                    continuation = nil
                }
            }

            let target = nativeTarget(.claudeCode)
            let gate = SlowRecheckGate()
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in
                        agent == .claudeCode ? .available(path: target.launcherPath, version: "2.1.352 (Claude Code)") : .missing
                    },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? target : nil },
                    maintain: { _, _, _ in },
                    latestVersion: { agent, _ in
                        agent == .claudeCode ? try await gate.latestVersion() : "0.0.0"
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
            state.startBannerUpdate(update)

            for _ in 0..<100 where await !gate.enteredRecheck {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(state.entries[.claudeCode]?.phase == "Checking latest version")

            await state.stop()
            #expect(!state.isBusy)
            #expect(state.bannerOutcomes[.claudeCode] == nil)
            #expect(await gate.latestCalls == 2)
        }

        @Test("Clicking Cancel via cancelUpdates during post-update version recheck stops immediately without re-querying the release feed")
        func cancelUpdatesDuringPostUpdateRecheckDoesNotRequery() async throws {
            actor SlowRecheckGate {
                var latestCalls = 0
                var enteredRecheck = false
                var continuation: CheckedContinuation<String, Error>?

                func latestVersion() async throws -> String {
                    latestCalls += 1
                    if latestCalls == 1 {
                        return "2.1.358"
                    }
                    enteredRecheck = true
                    return try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { continuation in
                            if Task.isCancelled {
                                continuation.resume(throwing: CancellationError())
                                return
                            }
                            self.continuation = continuation
                        }
                    } onCancel: {
                        Task { await self.cancelPending() }
                    }
                }

                private func cancelPending() {
                    continuation?.resume(throwing: CancellationError())
                    continuation = nil
                }
            }

            let target = nativeTarget(.claudeCode)
            let gate = SlowRecheckGate()
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in
                        agent == .claudeCode ? .available(path: target.launcherPath, version: "2.1.352 (Claude Code)") : .missing
                    },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? target : nil },
                    maintain: { _, _, _ in },
                    latestVersion: { agent, _ in
                        agent == .claudeCode ? try await gate.latestVersion() : "0.0.0"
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
            state.startBannerUpdate(update)

            for _ in 0..<100 where await !gate.enteredRecheck {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(state.entries[.claudeCode]?.phase == "Checking latest version")

            state.cancelUpdates()
            await state.waitForOperation()

            #expect(!state.isBusy)
            #expect(await gate.latestCalls == 2)
            if case let .failed(targetVersion, message) = state.bannerOutcomes[.claudeCode] {
                #expect(targetVersion == "2.1.358")
                #expect(message.contains("cancelled"))
            } else {
                Issue.record("Expected cancelled banner outcome, got \(String(describing: state.bannerOutcomes[.claudeCode]))")
            }
        }

        @Test("Switching channel when post-update recheck fails clears stale latestVersion and Retry verifies the new channel")
        func channelSwitchRecheckFailureClearsStaleTargetAndRetriesCleanly() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-channel-switch-\(UUID().uuidString)").resolvingSymlinksInPath()
            let configDir = root.appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let managedSettingsDir = root.appendingPathComponent("managed-settings")
            let managedPrefsDir = root.appendingPathComponent("managed-prefs")
            let target = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: root.appendingPathComponent(".local/bin/claude").path,
                binaryPath: root.appendingPathComponent(".local/share/claude/versions/2.1.350").path,
                source: .nativeClaude(home: root.path)
            )
            let settingsFile = configDir.appendingPathComponent("settings.json")

            actor ChannelFailureGate {
                var installedVersion = "2.1.350"
                var failStableCheck = true
                var maintainCalls = 0

                func inspect() -> AgentCLIAvailability {
                    .available(path: InstallableAgentCLI.claudeCode.nativePath(), version: "\(installedVersion) (Claude Code)")
                }

                func setFailStable(_ value: Bool) {
                    failStableCheck = value
                }

                func switchToStableAndUpdate(settingsFile: URL) throws {
                    maintainCalls += 1
                    try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: settingsFile)
                    installedVersion = "2.1.352"
                }

                func latestVersion(url: String) throws -> String {
                    if url.hasSuffix("/stable") {
                        if failStableCheck {
                            throw AgentCLIError(message: "stable endpoint timed out")
                        }
                        return "2.1.352"
                    }
                    return "2.1.358"
                }
            }

            let gate = ChannelFailureGate()
            let resolveSource: @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) -> AgentCLIReleaseSource? = { agent, installation in
                AgentCLIClient.releaseSource(
                    for: agent,
                    installation: installation,
                    environment: [:],
                    managedSettingsDirectory: managedSettingsDir,
                    managedPreferencesDirectory: managedPrefsDir,
                    userName: "testuser"
                )
            }
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in agent == .claudeCode ? await gate.inspect() : .missing },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? target : nil },
                    maintain: { _, _, _ in try await gate.switchToStableAndUpdate(settingsFile: settingsFile) },
                    latestVersion: { agent, installation in
                        guard agent == .claudeCode, let source = resolveSource(agent, installation) else { return "0.0.0" }
                        return try await gate.latestVersion(url: source.url.absoluteString)
                    },
                    releaseSource: resolveSource
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
            }

            // 1. Initial check runs on the default latest channel (2.1.358).
            state.start()
            await state.waitForOperation()
            let update = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            #expect(update.latestVersion == "2.1.358")

            // 2. Mid-flight switch to stable installs 2.1.352, but stable feed recheck times out.
            state.startBannerUpdate(update)
            await state.waitForOperation()

            #expect(state.entries[.claudeCode]?.latestVersion == nil)
            #expect(state.entries[.claudeCode]?.updateAvailable == false)
            if case let .failed(targetVersion, message) = state.bannerOutcomes[.claudeCode] {
                #expect(targetVersion == nil)
                #expect(message.contains("v2.1.352"))
                #expect(message.contains("could not be checked"))
                #expect(!message.contains("2.1.358"))
            } else {
                Issue.record("Expected unverified-channel failure, got \(String(describing: state.bannerOutcomes[.claudeCode]))")
            }

            // 3. Retrying while the stable feed is STILL failing must NOT invoke maintain or falsely report succeeded.
            state.retryBannerUpdate(.claudeCode)
            await state.waitForOperation()
            #expect(await gate.maintainCalls == 1)
            if case let .failed(targetVersion, message) = state.bannerOutcomes[.claudeCode] {
                #expect(targetVersion == nil)
                #expect(message.contains("could not be checked"))
            } else {
                Issue.record("Expected Retry to keep reporting unverified channel, got \(String(describing: state.bannerOutcomes[.claudeCode]))")
            }

            // 4. Once the stable feed responds with 2.1.352, Retry confirms the version via read-only check and succeeds without re-running maintain.
            await gate.setFailStable(false)
            state.retryBannerUpdate(.claudeCode)
            await state.waitForOperation()
            #expect(await gate.maintainCalls == 1)
            #expect(state.entries[.claudeCode]?.latestVersion == "2.1.352")
            #expect(state.bannerOutcomes[.claudeCode] == .succeeded(installedVersion: "2.1.352"))
            #expect(state.updates.isEmpty)
        }

        @Test("Manual refresh after switching installation source clears stale cross-channel latestVersion when check fails")
        func manualRefreshAfterSourceChangeClearsStaleLatestOnError() async throws {
            actor SourceSwitchGate {
                var managed = AgentCLIManagedInstallation(
                    agent: .claudeCode,
                    launcherPath: "/opt/homebrew/bin/claude",
                    binaryPath: "/opt/homebrew/Caskroom/claude-code@latest/2.1.356/claude",
                    source: .homebrew(prefix: "/opt/homebrew", cask: "claude-code@latest")
                )
                var installedVersion = "2.1.356"
                var failStable = false

                func inspect() -> AgentCLIAvailability {
                    .available(path: managed.launcherPath, version: "\(installedVersion) (Claude Code)")
                }

                func currentManaged() -> AgentCLIManagedInstallation {
                    managed
                }

                func switchToStableAndFail() {
                    managed = AgentCLIManagedInstallation(
                        agent: .claudeCode,
                        launcherPath: "/opt/homebrew/bin/claude",
                        binaryPath: "/opt/homebrew/Caskroom/claude-code/2.1.352/claude",
                        source: .homebrew(prefix: "/opt/homebrew", cask: "claude-code")
                    )
                    installedVersion = "2.1.352"
                    failStable = true
                }

                func latestVersion(for installation: AgentCLIManagedInstallation?) throws -> String {
                    if case .homebrew(_, "claude-code") = installation?.source {
                        if failStable {
                            throw AgentCLIError(message: "network offline")
                        }
                        return "2.1.352"
                    }
                    return "2.1.358"
                }
            }

            let gate = SourceSwitchGate()
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in agent == .claudeCode ? await gate.inspect() : .missing },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? await gate.currentManaged() : nil },
                    maintain: { _, _, _ in },
                    latestVersion: { agent, installation in
                        agent == .claudeCode ? try await gate.latestVersion(for: installation) : "0.0.0"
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
            #expect(state.entries[.claudeCode]?.latestVersion == "2.1.358")
            #expect(state.updates.first?.latestVersion == "2.1.358")

            await gate.switchToStableAndFail()
            state.refresh(.claudeCode)
            await state.waitForOperation()

            #expect(state.entries[.claudeCode]?.latestVersion == nil)
            #expect(state.entries[.claudeCode]?.updateAvailable == false)
            #expect(state.entries[.claudeCode]?.updateCheckError == "network offline")
            #expect(state.updates.isEmpty)
        }

        @Test("Switching channel while a version request is in flight discards the stale response on both success and timeout", arguments: [false, true])
        func inFlightChannelSwitchDiscardsStaleVersionResponse(failStableRetry: Bool) async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-inflight-switch-\(UUID().uuidString)").resolvingSymlinksInPath()
            let configDir = root.appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let managedSettingsDir = root.appendingPathComponent("managed-settings")
            let managedPrefsDir = root.appendingPathComponent("managed-prefs")
            let settingsFile = configDir.appendingPathComponent("settings.json")
            let target = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: root.appendingPathComponent(".local/bin/claude").path,
                binaryPath: root.appendingPathComponent(".local/share/claude/versions/2.1.352").path,
                source: .nativeClaude(home: root.path)
            )

            actor InFlightGate {
                var requestedURLs: [String] = []
                var latestEntered = false
                var releaseLatest: CheckedContinuation<Void, Never>?

                func fetch(url: String, failStable: Bool) async throws -> String {
                    requestedURLs.append(url)
                    if url.hasSuffix("/latest") {
                        latestEntered = true
                        await withCheckedContinuation { releaseLatest = $0 }
                        return "2.1.358"
                    }
                    if failStable {
                        throw AgentCLIError(message: "stable check timed out")
                    }
                    return "2.1.352"
                }

                func resumeLatest() {
                    releaseLatest?.resume()
                    releaseLatest = nil
                }
            }

            let gate = InFlightGate()
            let resolveSource: @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) -> AgentCLIReleaseSource? = { agent, installation in
                AgentCLIClient.releaseSource(
                    for: agent,
                    installation: installation,
                    environment: [:],
                    managedSettingsDirectory: managedSettingsDir,
                    managedPreferencesDirectory: managedPrefsDir,
                    userName: "testuser"
                )
            }
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in
                        agent == .claudeCode ? .available(path: target.launcherPath, version: "2.1.352 (Claude Code)") : .missing
                    },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? target : nil },
                    maintain: { _, _, _ in },
                    latestVersion: { _, _ in "0.0.0" },
                    releaseSource: resolveSource,
                    latestVersionForSource: { agent, source in
                        agent == .claudeCode ? try await gate.fetch(url: source.url.absoluteString, failStable: failStableRetry) : "0.0.0"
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
            for _ in 0..<100 where await !gate.latestEntered {
                try await Task.sleep(for: .milliseconds(10))
            }

            // Switch to stable while the latest request is still in flight, then let the stale latest response finish.
            try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: settingsFile)
            await gate.resumeLatest()
            await state.waitForOperation()

            let urls = await gate.requestedURLs
            #expect(urls == [
                "https://downloads.claude.ai/claude-code-releases/latest",
                "https://downloads.claude.ai/claude-code-releases/stable",
            ])
            #expect(state.updates.isEmpty)
            if failStableRetry {
                #expect(state.entries[.claudeCode]?.latestVersion == nil)
                #expect(state.entries[.claudeCode]?.updateCheckError == "stable check timed out")
            } else {
                #expect(state.entries[.claudeCode]?.latestVersion == "2.1.352")
                #expect(state.entries[.claudeCode]?.updateCheckError == nil)
            }
        }

        @Test("Switching channel while post-update recheck is in flight does not fall back to stale target version on timeout")
        func inFlightChannelSwitchDuringPostUpdateRecheckDoesNotReuseStaleTarget() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-post-inflight-\(UUID().uuidString)").resolvingSymlinksInPath()
            let configDir = root.appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let managedSettingsDir = root.appendingPathComponent("managed-settings")
            let managedPrefsDir = root.appendingPathComponent("managed-prefs")
            let settingsFile = configDir.appendingPathComponent("settings.json")
            let target = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: root.appendingPathComponent(".local/bin/claude").path,
                binaryPath: root.appendingPathComponent(".local/share/claude/versions/2.1.352").path,
                source: .nativeClaude(home: root.path)
            )

            actor PostRecheckGate {
                var latestFetches = 0
                var enteredPostRecheck = false
                var releasePostRecheck: CheckedContinuation<Void, Never>?

                func fetch(url: String) async throws -> String {
                    if url.hasSuffix("/latest") {
                        latestFetches += 1
                        if latestFetches == 1 {
                            return "2.1.358"
                        }
                        enteredPostRecheck = true
                        await withCheckedContinuation { releasePostRecheck = $0 }
                        return "2.1.358"
                    }
                    throw AgentCLIError(message: "stable feed unreachable")
                }

                func resumePostRecheck() {
                    releasePostRecheck?.resume()
                    releasePostRecheck = nil
                }
            }

            let gate = PostRecheckGate()
            let resolveSource: @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) -> AgentCLIReleaseSource? = { agent, installation in
                AgentCLIClient.releaseSource(
                    for: agent,
                    installation: installation,
                    environment: [:],
                    managedSettingsDirectory: managedSettingsDir,
                    managedPreferencesDirectory: managedPrefsDir,
                    userName: "testuser"
                )
            }
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in
                        agent == .claudeCode ? .available(path: target.launcherPath, version: "2.1.352 (Claude Code)") : .missing
                    },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? target : nil },
                    maintain: { _, _, _ in },
                    latestVersion: { _, _ in "0.0.0" },
                    releaseSource: resolveSource,
                    latestVersionForSource: { agent, source in
                        agent == .claudeCode ? try await gate.fetch(url: source.url.absoluteString) : "0.0.0"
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
            state.startBannerUpdate(update)

            for _ in 0..<100 where await !gate.enteredPostRecheck {
                try await Task.sleep(for: .milliseconds(10))
            }
            try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: settingsFile)
            await gate.resumePostRecheck()
            await state.waitForOperation()

            #expect(state.entries[.claudeCode]?.latestVersion == nil)
            if case let .failed(targetVersion, message) = state.bannerOutcomes[.claudeCode] {
                #expect(targetVersion == nil)
                #expect(message.contains("v2.1.352"))
                #expect(message.contains("could not be checked"))
                #expect(!message.contains("2.1.358"))
            } else {
                Issue.record("Expected unverified-channel failure without stale 2.1.358, got \(String(describing: state.bannerOutcomes[.claudeCode]))")
            }
        }

        @Test("Stale banner Update and Retry abort before running claude update when channel switched to stable, preventing downgrade while repair still works")
        func staleUpdateAndRetryPreventDowngradeAfterChannelSwitch() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-prevent-downgrade-\(UUID().uuidString)").resolvingSymlinksInPath()
            let configDir = root.appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let managedSettingsDir = root.appendingPathComponent("managed-settings")
            let managedPrefsDir = root.appendingPathComponent("managed-prefs")
            let settingsFile = configDir.appendingPathComponent("settings.json")
            let target = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: root.appendingPathComponent(".local/bin/claude").path,
                binaryPath: root.appendingPathComponent(".local/share/claude/versions/2.1.356").path,
                source: .nativeClaude(home: root.path)
            )

            actor DowngradeGuardGate {
                var installedVersion = "2.1.356"
                var maintainActions: [AgentCLIMaintenanceAction] = []
                var failFirstUpdate = false

                func setFailFirstUpdate(_ value: Bool) {
                    failFirstUpdate = value
                }

                func inspect() -> AgentCLIAvailability {
                    .available(path: InstallableAgentCLI.claudeCode.nativePath(), version: "\(installedVersion) (Claude Code)")
                }

                func maintain(_ action: AgentCLIMaintenanceAction) throws {
                    maintainActions.append(action)
                    if action == .update {
                        if failFirstUpdate {
                            failFirstUpdate = false
                            throw AgentCLIError(message: "temporary network error")
                        }
                        installedVersion = "2.1.352"
                    }
                }
            }

            let gate = DowngradeGuardGate()
            let resolveSource: @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) -> AgentCLIReleaseSource? = { agent, installation in
                AgentCLIClient.releaseSource(
                    for: agent,
                    installation: installation,
                    environment: [:],
                    managedSettingsDirectory: managedSettingsDir,
                    managedPreferencesDirectory: managedPrefsDir,
                    userName: "testuser"
                )
            }
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in agent == .claudeCode ? await gate.inspect() : .missing },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? target : nil },
                    maintain: { action, _, _ in try await gate.maintain(action) },
                    latestVersion: { _, _ in "0.0.0" },
                    releaseSource: resolveSource,
                    latestVersionForSource: { agent, source in
                        guard agent == .claudeCode else { return "0.0.0" }
                        return source.url.absoluteString.hasSuffix("/stable") ? "2.1.352" : "2.1.358"
                    }
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
            }

            // 1. Initial check on latest offers 2.1.358 for installed 2.1.356.
            state.start()
            await state.waitForOperation()
            let staleUpdate = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            #expect(staleUpdate.latestVersion == "2.1.358")

            // 2. Switch to stable before clicking Update -> update must NOT run, no downgrade, state refreshes to 2.1.352.
            try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: settingsFile)
            state.startBannerUpdate(staleUpdate)
            await state.waitForOperation()

            #expect(await gate.maintainActions.isEmpty)
            #expect(await gate.installedVersion == "2.1.356")
            #expect(state.entries[.claudeCode]?.latestVersion == "2.1.352")
            #expect(state.entries[.claudeCode]?.updateAvailable == false)
            #expect(state.updates.isEmpty)
            #expect(state.bannerOutcomes[.claudeCode] == nil)

            // 3. Preserved path: Repair Launch still succeeds even after channel change.
            state.maintain(.claudeCode, action: .repair)
            await state.waitForOperation()
            #expect(await gate.maintainActions == [.repair])
            #expect(await gate.installedVersion == "2.1.356")

            // 4. Retry path: fail on latest first, then switch to stable and click Retry -> must NOT run update or downgrade.
            try Data(#"{"autoUpdatesChannel":"latest"}"#.utf8).write(to: settingsFile)
            state.refresh(.claudeCode)
            await state.waitForOperation()
            let latestUpdate = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            await gate.setFailFirstUpdate(true)
            state.startBannerUpdate(latestUpdate)
            await state.waitForOperation()
            #expect(await gate.maintainActions == [.repair, .update])
            if case let .failed(targetVersion, _) = state.bannerOutcomes[.claudeCode] {
                #expect(targetVersion == "2.1.358")
            } else {
                Issue.record("Expected failed banner outcome on latest before switching to stable")
            }

            try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: settingsFile)
            state.retryBannerUpdate(.claudeCode)
            await state.waitForOperation()

            #expect(await gate.maintainActions == [.repair, .update])
            #expect(await gate.installedVersion == "2.1.356")
            #expect(state.entries[.claudeCode]?.latestVersion == "2.1.352")
            #expect(state.updates.isEmpty)
            #expect(state.bannerOutcomes[.claudeCode] == nil)
        }

        @Test("Switching installation source with the same latest version clears the previous source's failed banner")
        func crossSourceSameVersionClearsPreviousFailedBanner() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-cross-source-banner-\(UUID().uuidString)").resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let managedSettingsDir = root.appendingPathComponent("managed-settings")
            let managedPrefsDir = root.appendingPathComponent("managed-prefs")
            let brewLatest = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: "/opt/homebrew/bin/claude",
                binaryPath: "/opt/homebrew/Caskroom/claude-code@latest/2.1.356/claude",
                source: .homebrew(prefix: "/opt/homebrew", cask: "claude-code@latest")
            )
            let nativeClaude = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: root.appendingPathComponent(".local/bin/claude").path,
                binaryPath: root.appendingPathComponent(".local/share/claude/versions/2.1.356").path,
                source: .nativeClaude(home: root.path)
            )

            actor CrossSourceGate {
                var managed: AgentCLIManagedInstallation
                init(managed: AgentCLIManagedInstallation) {
                    self.managed = managed
                }

                func setManaged(_ value: AgentCLIManagedInstallation) {
                    managed = value
                }

                func inspect() -> AgentCLIAvailability {
                    .available(path: managed.launcherPath, version: "2.1.356 (Claude Code)")
                }
            }

            let gate = CrossSourceGate(managed: brewLatest)
            let resolveSource: @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) -> AgentCLIReleaseSource? = { agent, installation in
                AgentCLIClient.releaseSource(
                    for: agent,
                    installation: installation,
                    environment: [:],
                    managedSettingsDirectory: managedSettingsDir,
                    managedPreferencesDirectory: managedPrefsDir,
                    userName: "testuser"
                )
            }
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in agent == .claudeCode ? await gate.inspect() : .missing },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? await gate.managed : nil },
                    maintain: { _, _, _ in throw AgentCLIError(message: "brew failed") },
                    latestVersion: { _, _ in "0.0.0" },
                    releaseSource: resolveSource,
                    latestVersionForSource: { agent, _ in agent == .claudeCode ? "2.1.358" : "0.0.0" }
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
            }

            // 1. Homebrew claude-code@latest fails on 2.1.358.
            state.start()
            await state.waitForOperation()
            let brewUpdate = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            state.startBannerUpdate(brewUpdate)
            await state.waitForOperation()
            if case let .failed(targetVersion, _) = state.bannerOutcomes[.claudeCode] {
                #expect(targetVersion == "2.1.358")
            } else {
                Issue.record("Expected failed banner for Homebrew update")
            }

            // 2. Preserved path: refreshing on the SAME Homebrew source keeps the failed banner.
            state.refresh(.claudeCode)
            await state.waitForOperation()
            if case let .failed(targetVersion, _) = state.bannerOutcomes[.claudeCode] {
                #expect(targetVersion == "2.1.358")
            } else {
                Issue.record("Expected same-source refresh to preserve failed banner")
            }

            // 3. Switching to Native Claude (same version 2.1.358) clears the stale Homebrew failure and surfaces the new update.
            await gate.setManaged(nativeClaude)
            state.refresh(.claudeCode)
            await state.waitForOperation()

            #expect(state.bannerOutcomes[.claudeCode] == nil)
            let nativeUpdate = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            #expect(nativeUpdate.latestVersion == "2.1.358")
        }

        @Test("Switching command path or installation source while a version check is in flight discards the stale response and rechecks", arguments: [true, false])
        func inFlightInstallationChangeDuringCheckDiscardsStaleVersionAndRechecks(changeCommandPath: Bool) async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-inflight-install-change-\(UUID().uuidString)").resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let managedSettingsDir = root.appendingPathComponent("managed-settings")
            let managedPrefsDir = root.appendingPathComponent("managed-prefs")
            let nativeClaude = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: root.appendingPathComponent(".local/bin/claude").path,
                binaryPath: root.appendingPathComponent(".local/share/claude/versions/2.1.352").path,
                source: .nativeClaude(home: root.path)
            )
            let brewStable = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: "/opt/homebrew/bin/claude",
                binaryPath: "/opt/homebrew/Caskroom/claude-code/2.1.352/claude",
                source: .homebrew(prefix: "/opt/homebrew", cask: "claude-code")
            )

            actor InFlightInstallGate {
                var currentManaged: AgentCLIManagedInstallation
                var requestedURLs: [String] = []
                var nativeFetchEntered = false
                var releaseNativeFetch: CheckedContinuation<Void, Never>?

                init(initial: AgentCLIManagedInstallation) {
                    self.currentManaged = initial
                }

                func switchManaged(_ next: AgentCLIManagedInstallation) {
                    currentManaged = next
                }

                func managed(for command: String, native: AgentCLIManagedInstallation, brew: AgentCLIManagedInstallation, byCommand: Bool) -> AgentCLIManagedInstallation {
                    if byCommand {
                        return command == brew.launcherPath ? brew : native
                    }
                    return currentManaged
                }

                func fetch(url: String) async -> String {
                    requestedURLs.append(url)
                    if url.hasSuffix("/latest") {
                        nativeFetchEntered = true
                        await withCheckedContinuation { releaseNativeFetch = $0 }
                        return "2.1.358"
                    }
                    return "2.1.352"
                }

                func resumeNativeFetch() {
                    releaseNativeFetch?.resume()
                    releaseNativeFetch = nil
                }
            }

            let gate = InFlightInstallGate(initial: nativeClaude)
            var configuredCommand = changeCommandPath ? nativeClaude.launcherPath : "claude"
            let resolveSource: @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) -> AgentCLIReleaseSource? = { agent, installation in
                AgentCLIClient.releaseSource(
                    for: agent,
                    installation: installation,
                    environment: [:],
                    managedSettingsDirectory: managedSettingsDir,
                    managedPreferencesDirectory: managedPrefsDir,
                    userName: "testuser"
                )
            }
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, command in
                        guard agent == .claudeCode else { return .missing }
                        let resolved = await gate.managed(for: command, native: nativeClaude, brew: brewStable, byCommand: changeCommandPath)
                        return .available(path: resolved.launcherPath, version: "2.1.352 (Claude Code)")
                    },
                    install: { _, _ in },
                    managedInstallation: { agent, command in
                        guard agent == .claudeCode else { return nil }
                        return await gate.managed(for: command, native: nativeClaude, brew: brewStable, byCommand: changeCommandPath)
                    },
                    maintain: { _, _, _ in },
                    latestVersion: { _, _ in "0.0.0" },
                    releaseSource: resolveSource,
                    latestVersionForSource: { agent, source in
                        agent == .claudeCode ? await gate.fetch(url: source.url.absoluteString) : "0.0.0"
                    }
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    command: { $0 == .claudeCode ? configuredCommand : $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
            }

            state.start()
            for _ in 0..<100 where await !gate.nativeFetchEntered {
                try await Task.sleep(for: .milliseconds(10))
            }

            // Switch to Homebrew stable while the Native Claude latest request is still in flight.
            if changeCommandPath {
                configuredCommand = brewStable.launcherPath
            } else {
                await gate.switchManaged(brewStable)
            }
            await gate.resumeNativeFetch()
            await state.waitForOperation()

            let urls = await gate.requestedURLs
            #expect(urls == [
                "https://downloads.claude.ai/claude-code-releases/latest",
                "https://formulae.brew.sh/api/cask/claude-code.json",
            ])
            #expect(state.entries[.claudeCode]?.managedInstallation == brewStable)
            #expect(state.entries[.claudeCode]?.latestVersion == "2.1.352")
            #expect(state.updates.isEmpty)
        }

        @Test("Targetless Retry checks the channel read-only first, never downgrading an up-to-date CLI and upgrading only when newer")
        func noTargetRetryChecksBeforeUpdatingAndPreventsDowngrade() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-notarget-retry-\(UUID().uuidString)").resolvingSymlinksInPath()
            let configDir = root.appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let managedSettingsDir = root.appendingPathComponent("managed-settings")
            let managedPrefsDir = root.appendingPathComponent("managed-prefs")
            let settingsFile = configDir.appendingPathComponent("settings.json")
            let target = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: root.appendingPathComponent(".local/bin/claude").path,
                binaryPath: root.appendingPathComponent(".local/share/claude/versions/2.1.356").path,
                source: .nativeClaude(home: root.path)
            )

            actor RetryGuardGate {
                var installedVersion = "2.1.356"
                var stableLatest = "2.1.352"
                var failStable = true
                var updateCalls = 0

                func configure(installed: String? = nil, stableLatest: String? = nil, failStable: Bool? = nil) {
                    if let installed {
                        installedVersion = installed
                    }
                    if let stableLatest {
                        self.stableLatest = stableLatest
                    }
                    if let failStable {
                        self.failStable = failStable
                    }
                }

                func inspect() -> AgentCLIAvailability {
                    .available(path: InstallableAgentCLI.claudeCode.nativePath(), version: "\(installedVersion) (Claude Code)")
                }

                func maintain(settingsFile: URL) throws {
                    updateCalls += 1
                    if updateCalls == 1 {
                        // Mid-flight switch to stable during the initial update, leaving 2.1.356 installed.
                        try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: settingsFile)
                        return
                    }
                    installedVersion = stableLatest
                }

                func fetch(url: String) throws -> String {
                    if url.hasSuffix("/stable") {
                        if failStable {
                            throw AgentCLIError(message: "stable feed timed out")
                        }
                        return stableLatest
                    }
                    return "2.1.358"
                }
            }

            let gate = RetryGuardGate()
            let resolveSource: @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) -> AgentCLIReleaseSource? = { agent, installation in
                AgentCLIClient.releaseSource(
                    for: agent,
                    installation: installation,
                    environment: [:],
                    managedSettingsDirectory: managedSettingsDir,
                    managedPreferencesDirectory: managedPrefsDir,
                    userName: "testuser"
                )
            }
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in agent == .claudeCode ? await gate.inspect() : .missing },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? target : nil },
                    maintain: { _, _, _ in try await gate.maintain(settingsFile: settingsFile) },
                    latestVersion: { _, _ in "0.0.0" },
                    releaseSource: resolveSource,
                    latestVersionForSource: { agent, source in
                        agent == .claudeCode ? try await gate.fetch(url: source.url.absoluteString) : "0.0.0"
                    }
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
            }

            // 1. Start on latest (2.1.356 -> 2.1.358). Mid-flight switches to stable while stable feed times out.
            state.start()
            await state.waitForOperation()
            let initialUpdate = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            state.startBannerUpdate(initialUpdate)
            await state.waitForOperation()
            #expect(await gate.updateCalls == 1)
            if case let .failed(targetVersion, _) = state.bannerOutcomes[.claudeCode] {
                #expect(targetVersion == nil)
            } else {
                Issue.record("Expected targetless failure after stable recheck timeout")
            }

            // 2. Retry while stable feed still fails -> 0 upgrade calls, no downgrade.
            state.retryBannerUpdate(.claudeCode)
            await state.waitForOperation()
            #expect(await gate.updateCalls == 1)
            #expect(await gate.installedVersion == "2.1.356")

            // 3. Stable feed recovers with 2.1.352 (< installed 2.1.356) -> Retry runs read-only check only, 0 upgrade calls, no downgrade, no false success.
            await gate.configure(stableLatest: "2.1.352", failStable: false)
            state.retryBannerUpdate(.claudeCode)
            await state.waitForOperation()
            #expect(await gate.updateCalls == 1)
            #expect(await gate.installedVersion == "2.1.356")
            #expect(state.entries[.claudeCode]?.latestVersion == "2.1.352")
            #expect(state.bannerOutcomes[.claudeCode] == nil)
            #expect(state.updates.isEmpty)

            // 4. Working path: if installed is older (2.1.350) and stable feed later recovers with 2.1.353,
            //    targetless Retry checks first and then upgrades cleanly.
            let upgradeGate = RetryGuardGate()
            await upgradeGate.configure(installed: "2.1.350", stableLatest: "2.1.353", failStable: true)
            try Data(#"{"autoUpdatesChannel":"latest"}"#.utf8).write(to: settingsFile)
            let upgradeState = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in agent == .claudeCode ? await upgradeGate.inspect() : .missing },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? target : nil },
                    maintain: { _, _, _ in try await upgradeGate.maintain(settingsFile: settingsFile) },
                    latestVersion: { _, _ in "0.0.0" },
                    releaseSource: resolveSource,
                    latestVersionForSource: { agent, source in
                        agent == .claudeCode ? try await upgradeGate.fetch(url: source.url.absoluteString) : "0.0.0"
                    }
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
            }
            upgradeState.start()
            await upgradeState.waitForOperation()
            let partBUpdate = try #require(upgradeState.updates.first(where: { $0.agent == .claudeCode }))
            upgradeState.startBannerUpdate(partBUpdate)
            await upgradeState.waitForOperation()
            #expect(await upgradeGate.updateCalls == 1)

            await upgradeGate.configure(failStable: false)
            upgradeState.retryBannerUpdate(.claudeCode)
            await upgradeState.waitForOperation()
            #expect(await upgradeGate.updateCalls == 2)
            #expect(await upgradeGate.installedVersion == "2.1.353")
            #expect(upgradeState.bannerOutcomes[.claudeCode] == .succeeded(installedVersion: "2.1.353"))
        }

        @Test("Cross-source refresh clears the old failed banner before network returns and never silences the new source's same-version update")
        func crossSourceRefreshClearsFailedBannerBeforeNetworkCompletesAndNeverSilencesNewSource() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-cross-source-inflight-\(UUID().uuidString)").resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let managedSettingsDir = root.appendingPathComponent("managed-settings")
            let managedPrefsDir = root.appendingPathComponent("managed-prefs")
            let brewLatest = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: "/opt/homebrew/bin/claude",
                binaryPath: "/opt/homebrew/Caskroom/claude-code@latest/2.1.356/claude",
                source: .homebrew(prefix: "/opt/homebrew", cask: "claude-code@latest")
            )
            let nativeClaude = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: root.appendingPathComponent(".local/bin/claude").path,
                binaryPath: root.appendingPathComponent(".local/share/claude/versions/2.1.356").path,
                source: .nativeClaude(home: root.path)
            )

            actor InFlightCrossSourceGate {
                var managed: AgentCLIManagedInstallation
                var holdNativeFetch = true
                var nativeFetchEntered = false
                var releaseNativeFetch: CheckedContinuation<Void, Never>?

                init(managed: AgentCLIManagedInstallation) {
                    self.managed = managed
                }

                func setManaged(_ value: AgentCLIManagedInstallation) {
                    managed = value
                }

                func inspect() -> AgentCLIAvailability {
                    .available(path: managed.launcherPath, version: "2.1.356 (Claude Code)")
                }

                func fetch(url: String) async -> String {
                    if holdNativeFetch, url.contains("downloads.claude.ai") {
                        nativeFetchEntered = true
                        await withCheckedContinuation { releaseNativeFetch = $0 }
                    }
                    return "2.1.358"
                }

                func resumeNativeFetch() {
                    holdNativeFetch = false
                    releaseNativeFetch?.resume()
                    releaseNativeFetch = nil
                }
            }

            let gate = InFlightCrossSourceGate(managed: brewLatest)
            let resolveSource: @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) -> AgentCLIReleaseSource? = { agent, installation in
                AgentCLIClient.releaseSource(
                    for: agent,
                    installation: installation,
                    environment: [:],
                    managedSettingsDirectory: managedSettingsDir,
                    managedPreferencesDirectory: managedPrefsDir,
                    userName: "testuser"
                )
            }
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in agent == .claudeCode ? await gate.inspect() : .missing },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? await gate.managed : nil },
                    maintain: { _, _, _ in throw AgentCLIError(message: "brew failed") },
                    latestVersion: { _, _ in "0.0.0" },
                    releaseSource: resolveSource,
                    latestVersionForSource: { agent, source in
                        agent == .claudeCode ? await gate.fetch(url: source.url.absoluteString) : "0.0.0"
                    }
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
            }

            // 1. Fail on Homebrew claude-code@latest (target 2.1.358).
            state.start()
            await state.waitForOperation()
            let brewUpdate = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            state.startBannerUpdate(brewUpdate)
            await state.waitForOperation()
            #expect(state.bannerOutcomes[.claudeCode] != nil)

            // 2. Switch to Native Claude and start refresh; pause Native Claude's HTTP fetch in flight.
            await gate.setManaged(nativeClaude)
            state.refresh(.claudeCode)
            for _ in 0..<100 where await !gate.nativeFetchEntered {
                try await Task.sleep(for: .milliseconds(10))
            }

            // Old Homebrew failed banner must already be removed before Native Claude's HTTP completes,
            // and calling dismissBannerOutcome must not silence Native Claude's 2.1.358 update.
            #expect(state.bannerOutcomes[.claudeCode] == nil)
            state.dismissBannerOutcome(.claudeCode)

            await gate.resumeNativeFetch()
            await state.waitForOperation()

            let nativeUpdate = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            #expect(nativeUpdate.latestVersion == "2.1.358")

            // 3. Preserved path: dismissing a SAME-source failure still suppresses that version reminder.
            state.startBannerUpdate(nativeUpdate)
            await state.waitForOperation()
            #expect(state.bannerOutcomes[.claudeCode] != nil)
            state.dismissBannerOutcome(.claudeCode)
            #expect(state.bannerOutcomes[.claudeCode] == nil)
            #expect(state.updates.isEmpty)
        }

        @Test("Switching channel during post-update recheck, cancelling, and dismissing does not resurface the stale channel update")
        func channelSwitchThenCancelAndDismissDoesNotResurfaceStaleUpdate() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-cancel-switch-dismiss-\(UUID().uuidString)").resolvingSymlinksInPath()
            let configDir = root.appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let managedSettingsDir = root.appendingPathComponent("managed-settings")
            let managedPrefsDir = root.appendingPathComponent("managed-prefs")
            let settingsFile = configDir.appendingPathComponent("settings.json")
            let target = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: root.appendingPathComponent(".local/bin/claude").path,
                binaryPath: root.appendingPathComponent(".local/share/claude/versions/2.1.352").path,
                source: .nativeClaude(home: root.path)
            )

            actor CancelSwitchGate {
                var fetchCalls = 0
                var enteredRecheck = false
                var continuation: CheckedContinuation<String, Error>?

                func fetch() async throws -> String {
                    fetchCalls += 1
                    if fetchCalls == 1 {
                        return "2.1.358"
                    }
                    enteredRecheck = true
                    return try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { continuation in
                            if Task.isCancelled {
                                continuation.resume(throwing: CancellationError())
                                return
                            }
                            self.continuation = continuation
                        }
                    } onCancel: {
                        Task { await self.cancelPending() }
                    }
                }

                private func cancelPending() {
                    continuation?.resume(throwing: CancellationError())
                    continuation = nil
                }
            }

            let gate = CancelSwitchGate()
            let resolveSource: @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) -> AgentCLIReleaseSource? = { agent, installation in
                AgentCLIClient.releaseSource(
                    for: agent,
                    installation: installation,
                    environment: [:],
                    managedSettingsDirectory: managedSettingsDir,
                    managedPreferencesDirectory: managedPrefsDir,
                    userName: "testuser"
                )
            }
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in
                        agent == .claudeCode ? .available(path: target.launcherPath, version: "2.1.352 (Claude Code)") : .missing
                    },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? target : nil },
                    maintain: { _, _, _ in },
                    latestVersion: { _, _ in "0.0.0" },
                    releaseSource: resolveSource,
                    latestVersionForSource: { agent, _ in
                        agent == .claudeCode ? try await gate.fetch() : "0.0.0"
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
            #expect(update.latestVersion == "2.1.358")

            state.startBannerUpdate(update)
            for _ in 0..<100 where await !gate.enteredRecheck {
                try await Task.sleep(for: .milliseconds(10))
            }

            // Switch to stable while recheck is in flight, click Cancel, then dismiss the cancelled banner.
            try Data(#"{"autoUpdatesChannel":"stable"}"#.utf8).write(to: settingsFile)
            state.cancelUpdates()
            await state.waitForOperation()

            #expect(await gate.fetchCalls == 2)
            #expect(state.entries[.claudeCode]?.latestVersion == nil)
            #expect(state.entries[.claudeCode]?.latestVersionSource == nil)
            #expect(state.entries[.claudeCode]?.latestCheckedAt == nil)
            if case let .failed(targetVersion, message) = state.bannerOutcomes[.claudeCode] {
                #expect(targetVersion == nil)
                #expect(message.contains("cancelled"))
            } else {
                Issue.record("Expected targetless cancelled outcome, got \(String(describing: state.bannerOutcomes[.claudeCode]))")
            }

            state.dismissBannerOutcome(.claudeCode)
            #expect(state.bannerOutcomes[.claudeCode] == nil)
            #expect(state.updates.isEmpty)
            #expect(await gate.fetchCalls == 2)
        }

        @Test("Dismissing an old failed banner while a cross-source refresh is still probing --version does not silence the new source")
        func dismissDuringInstallProbeRefreshDoesNotSilenceNewSourceUpdate() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-probe-dismiss-\(UUID().uuidString)").resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let managedSettingsDir = root.appendingPathComponent("managed-settings")
            let managedPrefsDir = root.appendingPathComponent("managed-prefs")
            let brewLatest = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: "/opt/homebrew/bin/claude",
                binaryPath: "/opt/homebrew/Caskroom/claude-code@latest/2.1.356/claude",
                source: .homebrew(prefix: "/opt/homebrew", cask: "claude-code@latest")
            )
            let nativeClaude = AgentCLIManagedInstallation(
                agent: .claudeCode,
                launcherPath: root.appendingPathComponent(".local/bin/claude").path,
                binaryPath: root.appendingPathComponent(".local/share/claude/versions/2.1.356").path,
                source: .nativeClaude(home: root.path)
            )

            actor ProbeGate {
                var managed: AgentCLIManagedInstallation
                var holdNextInspect = false
                var inspectEntered = false
                var releaseInspect: CheckedContinuation<Void, Never>?

                init(managed: AgentCLIManagedInstallation) {
                    self.managed = managed
                }

                func switchTo(_ next: AgentCLIManagedInstallation, holdInspect: Bool) {
                    managed = next
                    holdNextInspect = holdInspect
                    inspectEntered = false
                }

                func inspect() async -> AgentCLIAvailability {
                    if holdNextInspect {
                        holdNextInspect = false
                        inspectEntered = true
                        await withCheckedContinuation { releaseInspect = $0 }
                    }
                    return .available(path: managed.launcherPath, version: "2.1.356 (Claude Code)")
                }

                func resumeInspect() {
                    releaseInspect?.resume()
                    releaseInspect = nil
                }
            }

            let gate = ProbeGate(managed: brewLatest)
            let resolveSource: @Sendable (InstallableAgentCLI, AgentCLIManagedInstallation?) -> AgentCLIReleaseSource? = { agent, installation in
                AgentCLIClient.releaseSource(
                    for: agent,
                    installation: installation,
                    environment: [:],
                    managedSettingsDirectory: managedSettingsDir,
                    managedPreferencesDirectory: managedPrefsDir,
                    userName: "testuser"
                )
            }
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in agent == .claudeCode ? await gate.inspect() : .missing },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .claudeCode ? await gate.managed : nil },
                    maintain: { _, _, _ in throw AgentCLIError(message: "brew failed") },
                    latestVersion: { _, _ in "0.0.0" },
                    releaseSource: resolveSource,
                    latestVersionForSource: { agent, _ in agent == .claudeCode ? "2.1.358" : "0.0.0" }
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
            }

            // 1. Homebrew claude-code@latest fails on 2.1.358.
            state.start()
            await state.waitForOperation()
            let brewUpdate = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            state.startBannerUpdate(brewUpdate)
            await state.waitForOperation()
            #expect(state.bannerOutcomes[.claudeCode] != nil)

            // 2. Switch to Native Claude and start refresh; pause inside inspect (--version probe) BEFORE managedInstallation/checkLatestVersion.
            await gate.switchTo(nativeClaude, holdInspect: true)
            state.refresh(.claudeCode)
            for _ in 0..<100 where await !gate.inspectEntered {
                try await Task.sleep(for: .milliseconds(10))
            }

            // Dismiss old Homebrew failed banner while --version probe is still running.
            #expect(state.entries[.claudeCode]?.activeOperation == .check)
            #expect(state.bannerOutcomes[.claudeCode] != nil)
            state.dismissBannerOutcome(.claudeCode)
            #expect(state.bannerOutcomes[.claudeCode] == nil)

            // Finish probing -> Native Claude's 2.1.358 update must NOT be silenced.
            await gate.resumeInspect()
            await state.waitForOperation()
            let nativeUpdate = try #require(state.updates.first(where: { $0.agent == .claudeCode }))
            #expect(nativeUpdate.latestVersion == "2.1.358")

            // 3. Preserved path: idle same-source Dismiss still silences that version.
            state.startBannerUpdate(nativeUpdate)
            await state.waitForOperation()
            #expect(state.entries[.claudeCode]?.activeOperation == nil)
            state.dismissBannerOutcome(.claudeCode)
            #expect(state.updates.isEmpty)
        }
    }
#endif

#if os(macOS)
    import CtrlxLoopbackTestSupport
    @testable import CtrlxCore
    import AntigravityPluginCore
    import AppKit
    import CtrlxCommon
    import CtrlxEncryption
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Dependencies
    import Foundation
    import SwiftUI
    import Testing
    @testable import ClaudeCodePluginCore
    @testable import CodexPluginCore
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerFeature

    @Suite("Agent plugin installation state") @MainActor
    struct AgentPluginInstallationsTests {
        @Test("Antigravity targets its Gemini root rather than another Agent's configuration")
        func antigravityHome() {
            let environment = ["CODEX_HOME": "/codex", "CLAUDE_CONFIG_DIR": "/claude", "ANTIGRAVITY_GEMINI_DIR": "/custom/gemini"]
            let home = URL(fileURLWithPath: "/fixture")
            let location = AgentPluginLocation(pluginID: "antigravity", configRoot: nil, environment: environment, home: home)
            #expect(location.configRoot == "/custom/gemini")
            #expect(location == AgentPluginLocation(pluginID: "antigravity", configRoot: "/custom/other/../gemini"))
            #expect(AgentPluginLocation(pluginID: "antigravity", configRoot: nil, environment: [:], home: home).configRoot == "/fixture/.gemini")
            #expect(AgentPluginLocation(pluginID: "antigravity", configRoot: "/explicit", environment: environment, home: home).configRoot == "/explicit")
        }

        @Test("Traex installation paths never borrow Codex or Claude configuration")
        func traexHome() {
            let environment = ["CODEX_HOME": "/other-codex", "CLAUDE_CONFIG_DIR": "/other-claude", "TRAE_HOME": "/selected-traex"]
            let home = URL(fileURLWithPath: "/fixture")
            #expect(AgentPluginLocation(pluginID: "traex", configRoot: nil, environment: environment, home: home).configRoot == "/selected-traex")
            #expect(AgentPluginLocation(pluginID: "traex", configRoot: nil, environment: [:], home: home).configRoot == "/fixture/.trae")
            #expect(AgentPluginLocation(pluginID: "traex", configRoot: "/explicit", environment: environment, home: home).configRoot == "/explicit")
        }

        private actor Core: AgentPluginMaintenance {
            var status: PluginInstallStatus = .installed(version: "1.0.0")
            var checks = 0
            var reinstalls = 0
            var checkedRoots: [String?] = []
            var reinstalledRoots: [String?] = []
            var failReinstall = false
            var failUninstall = false
            var uninstallQueryStatus: PluginInstallStatus = .notInstalled
            var blocked = false
            var resume: CheckedContinuation<Void, Never>?
            let checkStarted = AsyncStream<Void>.makeStream()
            func initialize(_: PluginEnv, host _: any PluginHost) { }
            func handleIngress(_: IngressFrame) -> PluginEvent? {
                nil
            }

            func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
            func refreshProjects() { }
            func commandForLaunch(projectPath _: String) -> LaunchCommand? {
                nil
            }

            func install(configRoot _: String?) -> InstallResult {
                .alreadyInstalled
            }

            func uninstall(configRoot _: String?) throws {
                if failUninstall {
                    throw AgentPluginInstallError("Native removal failed")
                }
                status = uninstallQueryStatus
            }

            func configureUninstall(fail: Bool) {
                failUninstall = fail
                uninstallQueryStatus = .checkFailed(message: "The original marketplace source no longer exists")
            }

            func applySettings(_: Data) -> SettingsResult {
                .applied
            }

            func shutdown() { }
            func bundledPluginVersion() -> String {
                "1.1.0"
            }

            func configure(_ status: PluginInstallStatus, fail: Bool = false, blocked: Bool = false) {
                self.status = status
                failReinstall = fail
                self.blocked = blocked
            }

            func unblock() {
                blocked = false
                resume?.resume()
                resume = nil
            }

            func installStatus(configRoot: String?) async -> PluginInstallStatus {
                checks += 1
                checkedRoots.append(configRoot)
                if blocked {
                    await withCheckedContinuation { resume = $0
                        checkStarted.continuation.yield(())
                    }
                }
                return status
            }

            func reinstall(configRoot: String?) throws -> PluginInstallStatus {
                reinstalls += 1
                reinstalledRoots.append(configRoot)
                status = .notInstalled
                if failReinstall {
                    throw AgentPluginInstallError("Install failed; retry")
                }
                status = .installed(version: "1.1.0")
                return status
            }
        }

        @Test("Startup checks all configured roots once and dismisses notices per root")
        func startup() async {
            let core = Core()
            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { _ in core }
            let locations = [AgentPluginLocation(pluginID: "codex", configRoot: nil), .init(pluginID: "codex", configRoot: "/second")]
            await service.checkAtStartup(locations + locations)
            await service.checkAtStartup(locations)
            #expect(await core.checks == 2)
            #expect(Set(service.updates) == Set(locations))
            service.dismiss(locations[0])
            await service.refresh(locations[0])
            #expect(service.updates == [locations[1]])
        }

        @Test("CLI status/reinstall share the UI's config-root lock and surface failures")
        func cliMaintenance() async {
            let core = Core()
            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { _ in core }
            func request(_ method: String) -> JSONRPCRequest {
                .init(id: "cli", method: "agentPlugin." + method, params: ["plugin_id": .string("codex"), "config_root": .string("/isolated")])
            }
            let status = await AgentPluginCLIService.handle(request("status"), installations: service)
            #expect(status.ok && status.result?["config_root"] == .string("/isolated"))
            #expect(status.result?["update_available"] == .bool(true))
            let installed = await AgentPluginCLIService.handle(request("reinstall"), installations: service)
            #expect(installed.ok && installed.result?["installed_version"] == .string("1.1.0"))
            #expect(installed.result?["bundled_version"] == .string("1.1.0"))
            #expect(await core.reinstalledRoots == ["/isolated"])
            await core.configure(.installed(version: "1.0.0"), fail: true)
            #expect(await AgentPluginCLIService.handle(request("reinstall"), installations: service).error?.code == "installation_failed")
            await core.configure(.installed(version: "1.0.0"), blocked: true)
            let first = Task { await AgentPluginCLIService.handle(request("status"), installations: service) }
            for await _ in core.checkStarted.stream {
                break
            }
            #expect(await AgentPluginCLIService.handle(request("reinstall"), installations: service).error?.code == "busy")
            await core.unblock()
            _ = await first.value
        }

        @Test("Only a known older installed version produces a notice", arguments: ["codex", "claude-code", "antigravity"])
        func versions(pluginID: String) async {
            let core = Core()
            let location = AgentPluginLocation(pluginID: pluginID, configRoot: nil)
            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { _ in core }
            for status: PluginInstallStatus in [.notInstalled, .agentUnavailable, .checkFailed(message: "offline"), .installed(version: nil), .installed(version: "unknown"), .installed(version: "1.1.0"), .installed(version: "2.0.0")] {
                await core.configure(status)
                await service.refresh(location)
                #expect(service.updates.isEmpty)
                #expect(service.installations[location]?.status == status)
            }
        }

        @Test("Failed reinstall shows actual remaining state and can be retried")
        func retry() async {
            let core = Core()
            let location = AgentPluginLocation(pluginID: "claude-code", configRoot: nil)
            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { _ in core }
            await core.configure(.installed(version: "1.0.0"), fail: true)
            await service.reinstall(location)
            #expect(service.installations[location]?.status == .notInstalled)
            #expect(service.installations[location]?.error != nil)
            #expect(service.installations[location]?.lastChange == nil)
            await core.configure(.notInstalled)
            await service.reinstall(location)
            #expect(service.installations[location]?.error == nil)
            #expect(service.installations[location]?.lastChange == .installed)
            #expect(service.installations[location]?.status == .installed(version: "1.1.0"))
        }

        @Test("Successful uninstall does not require a source listing; failure still shows remaining components", arguments: [false, true])
        func uninstallWithMissingSource(_ fails: Bool) async {
            let core = Core()
            let remaining = PluginInstallStatus.installed(version: "missing + hooks 1.0.0")
            await core.configure(remaining)
            await core.configureUninstall(fail: fails)
            let location = AgentPluginLocation(pluginID: "codex", configRoot: nil)
            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { _ in core }
            await service.uninstall(location)
            #expect(service.installations[location]?.status == (fails ? remaining : .notInstalled))
            #expect(service.installations[location]?.lastChange == (fails ? nil : .uninstalled))
            #expect((service.installations[location]?.error != nil) == fails)
            #expect(service.installations[location]?.isBusy == false)
            #expect(await core.checks == (fails ? 1 : 0))
        }

        @Test("Post-change notices distinguish reinstall from uninstall and clear on a failed operation", arguments: ["codex", "claude-code", "antigravity"])
        func changeNotices(pluginID: String) async {
            let core = Core()
            let location = AgentPluginLocation(pluginID: pluginID, configRoot: nil)
            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { _ in core }
            await service.reinstall(location)
            #expect(service.installations[location]?.lastChange == .installed)
            await service.uninstall(location)
            await service.refresh(location)
            #expect(service.installations[location]?.status == .notInstalled)
            #expect(service.installations[location]?.lastChange == .uninstalled)
            await core.configure(.notInstalled, fail: true)
            await service.reinstall(location)
            #expect(service.installations[location]?.lastChange == nil)
            #expect(service.installations[location]?.error != nil)
        }

        @Test("Overlapping checks and clicks do not launch a second operation")
        func serialization() async {
            let core = Core()
            let location = AgentPluginLocation(pluginID: "codex", configRoot: nil)
            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { _ in core }
            await core.configure(.installed(version: "1.0.0"), blocked: true)
            let refresh = Task { await service.refresh(location) }
            var iterator = core.checkStarted.stream.makeAsyncIterator()
            _ = await iterator.next()
            await service.refresh(location)
            await service.reinstall(location)
            #expect(service.installations[location]?.isBusy == true)
            #expect(await core.reinstalls == 0)
            await core.unblock()
            await refresh.value
            await service.reinstall(location)
            #expect(await core.reinstalls == 1)
            #expect(service.installations[location]?.isBusy == false)
        }

        @Test("Default and explicit config roots share one operation identity")
        func configRoots() {
            let root = AgentPluginLocation(pluginID: "codex", configRoot: nil, environment: ["CODEX_HOME": "/custom/codex"])
            #expect(root.configRoot == "/custom/codex")
            #expect(root == AgentPluginLocation(pluginID: "codex", configRoot: "/custom/other/../codex"))
            let claude = AgentPluginLocation(pluginID: "claude-code", configRoot: nil, environment: [:], home: URL(fileURLWithPath: "/test"))
            #expect(claude.configRoot == "/test/.claude")
        }

        @Test("Checks and reinstall preserve both Agent and configuration-folder identity")
        func independentTargets() async {
            let codex = Core()
            let claude = Core()
            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { id in id == "codex" ? codex : claude }
            let codexDefault = AgentPluginLocation(pluginID: "codex", configRoot: "/isolated/shared")
            let codexOther = AgentPluginLocation(pluginID: "codex", configRoot: "/isolated/other")
            let claudeDefault = AgentPluginLocation(pluginID: "claude-code", configRoot: "/isolated/shared")

            await service.checkAtStartup([codexDefault, codexOther, claudeDefault])
            #expect(await codex.checkedRoots == ["/isolated/shared", "/isolated/other"])
            #expect(await claude.checkedRoots == ["/isolated/shared"])
            service.dismiss(codexDefault)
            #expect(Set(service.updates) == [codexOther, claudeDefault])

            await service.reinstall(codexOther)
            #expect(await codex.reinstalledRoots == ["/isolated/other"])
            #expect(await claude.reinstalledRoots.isEmpty)
            #expect(service.installations[codexOther]?.lastChange == .installed)
            #expect(service.installations[codexDefault]?.lastChange == nil)
            #expect(service.installations[claudeDefault]?.lastChange == nil)
            #expect(service.updates == [claudeDefault])
        }

        private actor ParallelCore: AgentPluginMaintenance {
            let pluginID: String
            var statuses: [String: PluginInstallStatus] = [:]
            var activeRoots: Set<String> = []
            var maxConcurrent = 0
            var failRoots: Set<String> = []
            var holdRoots: Set<String> = []
            var continuations: [String: CheckedContinuation<Void, Never>] = [:]
            var reinstallCount = 0
            var statusQueryDuringHeld = false

            init(pluginID: String) {
                self.pluginID = pluginID
            }

            func initialize(_: PluginEnv, host _: any PluginHost) { }
            func handleIngress(_: IngressFrame) -> PluginEvent? {
                nil
            }

            func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
            func refreshProjects() { }
            func commandForLaunch(projectPath _: String) -> LaunchCommand? {
                nil
            }

            func install(configRoot _: String?) -> InstallResult {
                .alreadyInstalled
            }

            func uninstall(configRoot: String?) {
                statuses[configRoot ?? "default"] = .notInstalled
            }

            func applySettings(_: Data) -> SettingsResult {
                .applied
            }

            func shutdown() { }
            func bundledPluginVersion() -> String {
                "1.1.0"
            }

            func configure(root: String, status: PluginInstallStatus, hold: Bool = false, fail: Bool = false) {
                statuses[root] = status
                if hold {
                    holdRoots.insert(root)
                } else {
                    holdRoots.remove(root)
                }
                if fail {
                    failRoots.insert(root)
                } else {
                    failRoots.remove(root)
                }
            }

            func release(root: String) {
                holdRoots.remove(root)
                continuations.removeValue(forKey: root)?.resume()
            }

            func releaseAll() {
                holdRoots.removeAll()
                let pending = continuations
                continuations.removeAll()
                for continuation in pending.values {
                    continuation.resume()
                }
            }

            func isActive(root: String) -> Bool {
                activeRoots.contains(root)
            }

            func installStatus(configRoot: String?) -> PluginInstallStatus {
                statuses[configRoot ?? "default"] ?? .installed(version: "1.0.0")
            }

            func reinstall(configRoot: String?) async throws -> PluginInstallStatus {
                let key = configRoot ?? "default"
                reinstallCount += 1
                activeRoots.insert(key)
                maxConcurrent = max(maxConcurrent, activeRoots.count)
                defer { activeRoots.remove(key) }
                if holdRoots.contains(key) {
                    await withCheckedContinuation { continuation in
                        if !holdRoots.contains(key) {
                            continuation.resume()
                            return
                        }
                        continuations[key] = continuation
                    }
                }
                if failRoots.contains(key) {
                    statuses[key] = .installed(version: "1.0.0")
                    throw AgentPluginInstallError("Reinstall failed for \(pluginID)")
                }
                statuses[key] = .installed(version: "1.1.0")
                return .installed(version: "1.1.0")
            }
        }

        @Test("Clicking Update on multiple CtrlX plugins and config roots runs all upgrades in parallel")
        func parallelBannerPluginUpdates() async throws {
            let codexCore = ParallelCore(pluginID: "codex")
            let claudeCore = ParallelCore(pluginID: "claude-code")
            let agyCore = ParallelCore(pluginID: "antigravity")
            let locCodex1 = AgentPluginLocation(pluginID: "codex", configRoot: "/isolated/codex-1")
            let locCodex2 = AgentPluginLocation(pluginID: "codex", configRoot: "/isolated/codex-2")
            let locClaude = AgentPluginLocation(pluginID: "claude-code", configRoot: "/isolated/claude")
            let locAgy = AgentPluginLocation(pluginID: "antigravity", configRoot: "/isolated/gemini")
            await codexCore.configure(root: "/isolated/codex-1", status: .installed(version: "1.0.0"), hold: true)
            await codexCore.configure(root: "/isolated/codex-2", status: .installed(version: "1.0.0"), hold: true)
            await claudeCore.configure(root: "/isolated/claude", status: .installed(version: "1.0.0"), hold: true)
            await agyCore.configure(root: "/isolated/gemini", status: .installed(version: "1.0.0"), hold: true)

            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { id in
                switch id {
                case "codex": codexCore
                case "claude-code": claudeCore
                default: agyCore
                }
            }
            await service.checkAtStartup([locCodex1, locCodex2, locClaude, locAgy])
            #expect(service.updates.count == 4)

            // Each click immediately reveals the next pending update in the banner.
            for expectedRemaining in stride(from: 3, through: 0, by: -1) {
                let next = try #require(service.updates.first)
                service.startUpdate(next, fromBanner: true)
                #expect(service.updates.count == expectedRemaining)
            }
            #expect(service.activeUpdates.count == 4)

            // Wait until all 4 are inside reinstall concurrently (2 same-plugin roots + 2 other plugins).
            for _ in 0..<100 {
                if
                    await codexCore.activeRoots.count == 2,
                    await claudeCore.isActive(root: "/isolated/claude"),
                    await agyCore.isActive(root: "/isolated/gemini") {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await codexCore.maxConcurrent == 2)
            #expect(await claudeCore.isActive(root: "/isolated/claude"))
            #expect(await agyCore.isActive(root: "/isolated/gemini"))

            await codexCore.releaseAll()
            await claudeCore.releaseAll()
            await agyCore.releaseAll()
            await service.waitForOperations()

            #expect(service.updates.isEmpty)
            #expect(service.activeUpdates.isEmpty)
            #expect(service.bannerOutcomeItems.count == 4)
            for item in service.bannerOutcomeItems {
                #expect(item.outcome == .succeeded(installedVersion: "1.1.0"))
            }
            service.dismissSucceededBannerOutcomes()
            #expect(service.bannerOutcomeItems.isEmpty)
        }

        @Test("Plugin banner failures allow isolated retry and dismissal without affecting parallel successes")
        func pluginBannerFailureRetryAndDismiss() async {
            let codexCore = ParallelCore(pluginID: "codex")
            let claudeCore = ParallelCore(pluginID: "claude-code")
            let locCodex = AgentPluginLocation(pluginID: "codex", configRoot: "/isolated/codex")
            let locClaude = AgentPluginLocation(pluginID: "claude-code", configRoot: "/isolated/claude")
            await codexCore.configure(root: "/isolated/codex", status: .installed(version: "1.0.0"), fail: true)
            await claudeCore.configure(root: "/isolated/claude", status: .installed(version: "1.0.0"), fail: false)

            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { id in
                id == "codex" ? codexCore : claudeCore
            }
            await service.checkAtStartup([locCodex, locClaude])
            service.startUpdate(locCodex, fromBanner: true)
            service.startUpdate(locClaude, fromBanner: true)
            await service.waitForOperations()

            #expect(service.bannerOutcomes[locClaude] == .succeeded(installedVersion: "1.1.0"))
            if case let .failed(version, message) = service.bannerOutcomes[locCodex] {
                #expect(version == "1.1.0")
                #expect(message.contains("Reinstall failed"))
            } else {
                Issue.record("Expected failed banner outcome for codex")
            }

            // Retrying codex clears failure once fixed.
            await codexCore.configure(root: "/isolated/codex", status: .installed(version: "1.0.0"), fail: false)
            service.startUpdate(locCodex, fromBanner: true)
            await service.waitForOperations()
            #expect(service.bannerOutcomes[locCodex] == .succeeded(installedVersion: "1.1.0"))

            // Dismissing a failed outcome suppresses re-showing that version.
            await codexCore.configure(root: "/isolated/codex", status: .installed(version: "1.0.0"), fail: true)
            await service.refresh(locCodex)
            service.startUpdate(locCodex, fromBanner: true)
            await service.waitForOperations()
            service.dismissBannerOutcome(locCodex)
            #expect(service.bannerOutcomes[locCodex] == nil)
            #expect(service.updates.isEmpty)
        }

        @Test("Shared maintenance coordinator runs different-agent CLI and plugin updates in parallel while serializing same-agent pairs")
        func crossServiceCoordinationWithCLIUpdates() async throws {
            actor CLIGate {
                var active: Set<InstallableAgentCLI> = []
                var hold: Set<InstallableAgentCLI> = []
                var continuations: [InstallableAgentCLI: CheckedContinuation<Void, Error>] = [:]
                var statuses: [InstallableAgentCLI: AgentCLIAvailability] = [:]
                var targets: [InstallableAgentCLI: AgentCLIManagedInstallation] = [:]
                var latest: [InstallableAgentCLI: String] = [:]

                func setup(_ agent: InstallableAgentCLI, version: String, latest: String) {
                    let source: AgentCLIManagedInstallation.Source = switch agent {
                    case .codex: .nativeCodex(home: "/native/codex")
                    case .claudeCode: .nativeClaude(home: "/native/claude")
                    case .antigravity: .nativeAntigravity(home: "/native/agy")
                    }
                    let target = AgentCLIManagedInstallation(agent: agent, launcherPath: agent.nativePath(), binaryPath: "/native/bin/\(agent.command)", source: source)
                    statuses[agent] = .available(path: target.launcherPath, version: version)
                    targets[agent] = target
                    self.latest[agent] = latest
                }

                func holdAgent(_ agent: InstallableAgentCLI) {
                    hold.insert(agent)
                }

                func release(_ agent: InstallableAgentCLI) {
                    hold.remove(agent)
                    continuations.removeValue(forKey: agent)?.resume()
                }

                func isActive(_ agent: InstallableAgentCLI) -> Bool {
                    active.contains(agent)
                }

                func inspect(_ agent: InstallableAgentCLI) -> AgentCLIAvailability {
                    statuses[agent] ?? .missing
                }

                func target(_ agent: InstallableAgentCLI) -> AgentCLIManagedInstallation? {
                    targets[agent]
                }

                func latestVersion(_ agent: InstallableAgentCLI) -> String {
                    latest[agent] ?? "0.0.0"
                }

                func maintain(_ target: AgentCLIManagedInstallation) async throws {
                    let agent = target.agent
                    active.insert(agent)
                    defer { active.remove(agent) }
                    if hold.contains(agent) {
                        try await withTaskCancellationHandler {
                            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                                if Task.isCancelled {
                                    continuation.resume(throwing: CancellationError())
                                    return
                                }
                                if !hold.contains(agent) {
                                    continuation.resume()
                                    return
                                }
                                continuations[agent] = continuation
                            }
                        } onCancel: {
                            Task { await self.cancel(agent) }
                        }
                    }
                    if let next = latest[agent] {
                        statuses[agent] = .available(path: target.launcherPath, version: next)
                    }
                }

                private func cancel(_ agent: InstallableAgentCLI) {
                    continuations.removeValue(forKey: agent)?.resume(throwing: CancellationError())
                }
            }

            let coordinator = AgentMaintenanceCoordinator()
            let cliGate = CLIGate()
            await cliGate.setup(.codex, version: "1.0.0", latest: "1.1.0")
            await cliGate.setup(.antigravity, version: "1.6.1", latest: "1.6.2")
            await cliGate.holdAgent(.codex)

            let codexPluginCore = ParallelCore(pluginID: "codex")
            let claudePluginCore = ParallelCore(pluginID: "claude-code")
            let agyPluginCore = ParallelCore(pluginID: "antigravity")
            let locCodex = AgentPluginLocation(pluginID: "codex", configRoot: "/isolated/codex")
            let locClaude = AgentPluginLocation(pluginID: "claude-code", configRoot: "/isolated/claude")
            let locAgy = AgentPluginLocation(pluginID: "antigravity", configRoot: "/isolated/gemini")
            await codexPluginCore.configure(root: "/isolated/codex", status: .installed(version: "1.0.0"))
            await claudePluginCore.configure(root: "/isolated/claude", status: .installed(version: "1.0.0"), hold: true)
            await agyPluginCore.configure(root: "/isolated/gemini", status: .installed(version: "1.0.0"), hold: true)

            let cliService = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in await cliGate.inspect(agent) },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in await cliGate.target(agent) },
                    maintain: { _, target, _ in try await cliGate.maintain(target) },
                    latestVersion: { agent, _ in await cliGate.latestVersion(agent) }
                )
            } operation: {
                AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    coordinator: coordinator,
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
            }
            let pluginService = AgentPluginInstallations(reminders: .inMemory(channel: .plugin), coordinator: coordinator) { id in
                switch id {
                case "codex": codexPluginCore
                case "claude-code": claudePluginCore
                default: agyPluginCore
                }
            }

            cliService.start()
            await cliService.waitForOperation()
            await pluginService.checkAtStartup([locCodex, locClaude, locAgy])

            // 1. Start Codex CLI update first, then start BOTH Claude plugin (different agent) and Codex plugin (same agent).
            let codexCLIUpdate = try #require(cliService.updates.first(where: { $0.agent == .codex }))
            cliService.startBannerUpdate(codexCLIUpdate)
            for _ in 0..<100 where await !cliGate.isActive(.codex) {
                try await Task.sleep(for: .milliseconds(10))
            }

            pluginService.startUpdate(locClaude, fromBanner: true)
            pluginService.startUpdate(locCodex, fromBanner: true)

            // Different agent (Claude plugin) runs immediately in parallel; same agent (Codex plugin) waits.
            for _ in 0..<100 {
                if
                    await claudePluginCore.isActive(root: "/isolated/claude"),
                    pluginService.installations[locCodex]?.phase == "Waiting for CLI update…" {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await cliGate.isActive(.codex))
            #expect(await claudePluginCore.isActive(root: "/isolated/claude"))
            #expect(await codexPluginCore.reinstallCount == 0)
            #expect(pluginService.installations[locCodex]?.phase == "Waiting for CLI update…")

            // 2. Also test reverse order on Antigravity: plugin starts first, CLI waits until plugin finishes.
            pluginService.startUpdate(locAgy, fromBanner: true)
            for _ in 0..<100 where await !agyPluginCore.isActive(root: "/isolated/gemini") {
                try await Task.sleep(for: .milliseconds(10))
            }
            let agyCLIUpdate = try #require(cliService.updates.first(where: { $0.agent == .antigravity }))
            cliService.startBannerUpdate(agyCLIUpdate)
            for _ in 0..<100 where cliService.entries[.antigravity]?.phase != "Waiting for CtrlX plugin update" {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await !cliGate.isActive(.antigravity))
            #expect(cliService.entries[.antigravity]?.phase == "Waiting for CtrlX plugin update")

            // Release all gates; queued same-agent counterparts finish cleanly.
            await cliGate.release(.codex)
            await claudePluginCore.releaseAll()
            await agyPluginCore.releaseAll()
            await cliService.waitForOperation()
            await pluginService.waitForOperations()

            #expect(cliService.bannerOutcomes[.codex] == .succeeded(installedVersion: "1.1.0"))
            #expect(cliService.bannerOutcomes[.antigravity] == .succeeded(installedVersion: "1.6.2"))
            #expect(pluginService.bannerOutcomes[locCodex] == .succeeded(installedVersion: "1.1.0"))
            #expect(pluginService.bannerOutcomes[locClaude] == .succeeded(installedVersion: "1.1.0"))
            #expect(pluginService.bannerOutcomes[locAgy] == .succeeded(installedVersion: "1.1.0"))
        }

        @Test("Cancelling a queued writer in AgentMaintenanceCoordinator unblocks waiting readers")
        func cancelledWriterUnblocksQueuedReaders() async throws {
            let coordinator = AgentMaintenanceCoordinator()
            let reader1Entered = AsyncStream<Void>.makeStream()
            let reader1Release = AsyncStream<Void>.makeStream()
            let writerWaiting = AsyncStream<Void>.makeStream()

            let reader1 = Task {
                try await coordinator.withAgentShared("codex") {
                    reader1Entered.continuation.yield(())
                    for await _ in reader1Release.stream {
                        break
                    }
                }
            }
            for await _ in reader1Entered.stream {
                break
            }

            // Writer queues behind reader1.
            let writer = Task {
                try await coordinator.withAgentExclusive("codex", onWait: {
                    writerWaiting.continuation.yield(())
                }) { }
            }
            for await _ in writerWaiting.stream {
                break
            }

            // Reader2 queues behind writer due to FIFO ordering.
            let reader2Entered = AsyncStream<Void>.makeStream()
            let reader2Waiting = AsyncStream<Void>.makeStream()
            let reader2 = Task {
                try await coordinator.withAgentShared("codex", onWait: {
                    reader2Waiting.continuation.yield(())
                }) {
                    reader2Entered.continuation.yield(())
                }
            }
            for await _ in reader2Waiting.stream {
                break
            }

            // Cancelling writer must immediately wake reader2 while reader1 is still active.
            writer.cancel()
            do {
                try await writer.value
                Issue.record("Expected writer cancellation")
            } catch is CancellationError { }

            for await _ in reader2Entered.stream {
                break
            }
            try await reader2.value

            _ = reader1Release.continuation.yield(())
            try await reader1.value
        }

        @Test("Symlink and real path to the same config directory deduplicate reminders and serialize writes")
        func symlinkAliasDeduplicatesBannerAndSerializesWrites() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-plugin-alias-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let realDir = root.appendingPathComponent("real-codex")
            let linkDir = root.appendingPathComponent("link-codex")
            try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

            let core = ParallelCore(pluginID: "codex")
            let linkLoc = AgentPluginLocation(pluginID: "codex", configRoot: linkDir.path)
            let realLoc = AgentPluginLocation(pluginID: "codex", configRoot: realDir.path)
            #expect(linkLoc != realLoc)
            #expect(linkLoc.canonicalIdentity == realLoc.canonicalIdentity)

            await core.configure(root: linkDir.path, status: .installed(version: "1.0.0"), hold: true)
            await core.configure(root: realDir.path, status: .installed(version: "1.0.0"), hold: true)

            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { _ in core }
            await service.checkAtStartup([linkLoc, realLoc])
            #expect(service.updates.count == 1)

            // Even if Settings explicitly refreshes the alias path, updates stays deduplicated.
            await service.refresh(realLoc)
            #expect(service.updates.count == 1)

            // Updating through the symlink marks the real path busy for both UI and RPC.
            service.startUpdate(linkLoc, fromBanner: true)
            #expect(service.updates.isEmpty)
            #expect(service.isBusy(realLoc))
            service.startUpdate(realLoc, fromBanner: true)
            let rpc = await AgentPluginCLIService.handle(
                .init(id: "alias", method: "agentPlugin.reinstall", params: ["plugin_id": .string("codex"), "config_root": .string(realDir.path)]),
                installations: service
            )
            #expect(rpc.error?.code == "busy")

            for _ in 0..<100 where await !core.isActive(root: linkDir.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await core.maxConcurrent == 1)
            #expect(await core.reinstallCount == 1)

            await core.releaseAll()
            await service.waitForOperations()
            #expect(service.bannerOutcomes[linkLoc] == .succeeded(installedVersion: "1.1.0"))
            #expect(service.installations[realLoc]?.status == .installed(version: "1.1.0"))
            #expect(service.updates.isEmpty)
        }

        @Test(
            "Stopping plugin installations cancels blocked native installer subprocesses promptly without running follow-up commands",
            arguments: ["codex", "claude-code", "traex"]
        )
        func stopCancelsBlockedInstallerSubprocessPromptly(pluginID: String) async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-plugin-cancel-\(pluginID)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let bundle = root.appendingPathComponent("bundle")
            let manifestDir = pluginID == "claude-code" ? ".claude-plugin" : ".codex-plugin"
            let skillsManifest = bundle.appendingPathComponent("ctrlx/\(manifestDir)/plugin.json")
            let hooksManifest = bundle.appendingPathComponent("ctrlx-hooks/\(manifestDir)/plugin.json")
            try FileManager.default.createDirectory(at: skillsManifest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: hooksManifest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"name":"ctrlx","version":"1.1.0"}"#.utf8).write(to: skillsManifest)
            try Data(#"{"name":"ctrlx-hooks","version":"1.1.0"}"#.utf8).write(to: hooksManifest)

            let configRoot = root.appendingPathComponent("home")
            if pluginID == "traex" {
                for name in ["ctrlx", "ctrlx-hooks"] {
                    let cache = configRoot.appendingPathComponent("plugins/cache/ctrlx/\(name)")
                    let installedManifest = cache.appendingPathComponent("1.0.0/.codex-plugin/plugin.json")
                    try FileManager.default.createDirectory(at: installedManifest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data("1.0.0\n".utf8).write(to: cache.appendingPathComponent(".active-version"))
                    try Data(#"{"name":"\#(name)","version":"1.0.0"}"#.utf8).write(to: installedManifest)
                }
            }

            let logFile = root.appendingPathComponent("calls.log")
            let enteredFile = root.appendingPathComponent("entered")
            let fakeCLI = root.appendingPathComponent("fake-\(pluginID)")
            let listOutput = switch pluginID {
            case "claude-code":
                #"[{"id":"ctrlx@ctrlx","version":"1.0.0","scope":"user"},{"id":"ctrlx-hooks@ctrlx","version":"1.0.0","scope":"user"}]"#
            case "traex":
                "Plugins:\nid: ctrlx@ctrlx\nid: ctrlx-hooks@ctrlx\n"
            default:
                "PLUGIN STATUS\nctrlx@ctrlx installed 1.0.0\nctrlx-hooks@ctrlx installed 1.0.0\n"
            }
            let script = """
            #!/bin/sh
            printf '%s\\n' "$*" >> "\(logFile.path)"
            if [ "$1" = "plugin" ] && [ "$2" = "list" ]; then
              cat <<'EOF'
            \(listOutput)
            EOF
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "marketplace" ] && [ "$3" = "add" ]; then
              touch "\(enteredFile.path)"
              sleep 30
              exit 0
            fi
            exit 0
            """
            try Data(script.utf8).write(to: fakeCLI)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)

            actor LiveInstallerCore: AgentPluginMaintenance {
                let pluginID: String
                let command: String
                let bundle: URL
                init(pluginID: String, command: String, bundle: URL) {
                    self.pluginID = pluginID
                    self.command = command
                    self.bundle = bundle
                }

                func initialize(_: PluginEnv, host _: any PluginHost) { }
                func handleIngress(_: IngressFrame) -> PluginEvent? {
                    nil
                }

                func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
                func refreshProjects() { }
                func commandForLaunch(projectPath _: String) -> LaunchCommand? {
                    nil
                }

                func applySettings(_: Data) -> SettingsResult {
                    .applied
                }

                func shutdown() { }

                func install(configRoot: String?) async throws -> InstallResult {
                    switch pluginID {
                    case "claude-code":
                        try await ClaudeCodeCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).install(configRoot: configRoot)
                    case "traex":
                        try await TraexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).install(configRoot: configRoot)
                    default:
                        try await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).install(configRoot: configRoot)
                    }
                }

                func reinstall(configRoot: String?) async throws -> PluginInstallStatus {
                    switch pluginID {
                    case "claude-code":
                        try await ClaudeCodeCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).reinstall(configRoot: configRoot)
                    case "traex":
                        try await TraexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).reinstall(configRoot: configRoot)
                    default:
                        try await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).reinstall(configRoot: configRoot)
                    }
                }

                func uninstall(configRoot: String?) async throws {
                    switch pluginID {
                    case "claude-code":
                        try await ClaudeCodeCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).uninstall(configRoot: configRoot)
                    case "traex":
                        try await TraexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).uninstall(configRoot: configRoot)
                    default:
                        try await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).uninstall(configRoot: configRoot)
                    }
                }

                func installStatus(configRoot: String?) async -> PluginInstallStatus {
                    switch pluginID {
                    case "claude-code":
                        await ClaudeCodeCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).installStatus(configRoot: configRoot)
                    case "traex":
                        await TraexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).installStatus(configRoot: configRoot)
                    default:
                        await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).installStatus(configRoot: configRoot)
                    }
                }

                func bundledPluginVersion() async throws -> String {
                    switch pluginID {
                    case "claude-code":
                        try await ClaudeCodeCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).bundledVersion()
                    case "traex":
                        try await TraexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).bundledVersion()
                    default:
                        try await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).bundledVersion()
                    }
                }
            }

            let core = LiveInstallerCore(pluginID: pluginID, command: fakeCLI.path, bundle: bundle)
            let location = AgentPluginLocation(pluginID: pluginID, configRoot: configRoot.path)
            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { _ in core }

            await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[AgentPluginResourceClient.self] = .liveValue
                $0[AccountConfigurationClient.self] = .liveValue
            } operation: {
                await service.refresh(location)
                #expect(service.updates == [location])

                service.startUpdate(location, fromBanner: true)
                for _ in 0..<200 where !FileManager.default.fileExists(atPath: enteredFile.path) {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                #expect(FileManager.default.fileExists(atPath: enteredFile.path))

                let started = ContinuousClock.now
                await service.stop()
                let elapsed = started.duration(to: .now)
                #expect(elapsed < .seconds(5))
                #expect(!service.isBusy(location))

                let calls = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
                #expect(!calls.contains("plugin add"))
                #expect(!calls.contains("plugin update"))
                #expect(!calls.contains("plugin install"))
                #expect(!calls.contains("marketplace list"))
            }
        }

        @Test("Host shutdown sequence cancels concurrent CLI and plugin upgrades without spawning post-cancel status probes")
        func hostShutdownSequenceStopsConcurrentCLIAndPluginWithoutPostCancelStatusProbe() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-concurrent-quit-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let bundle = root.appendingPathComponent("bundle")
            let skillsManifest = bundle.appendingPathComponent("ctrlx/.codex-plugin/plugin.json")
            let hooksManifest = bundle.appendingPathComponent("ctrlx-hooks/.codex-plugin/plugin.json")
            try FileManager.default.createDirectory(at: skillsManifest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: hooksManifest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"name":"ctrlx","version":"1.1.0"}"#.utf8).write(to: skillsManifest)
            try Data(#"{"name":"ctrlx-hooks","version":"1.1.0"}"#.utf8).write(to: hooksManifest)

            let pluginLog = root.appendingPathComponent("plugin-calls.log")
            let pluginEntered = root.appendingPathComponent("plugin-entered")
            let listCounter = root.appendingPathComponent("list-count")
            let fakeCodex = root.appendingPathComponent("fake-codex")
            // First `plugin list` returns 1.0.0 quickly; any post-cancel second `plugin list`
            // intentionally sleeps 30s to catch a shutdown status-probe leak.
            let pluginScript = """
            #!/bin/sh
            printf '%s\\n' "$*" >> "\(pluginLog.path)"
            if [ "$1" = "plugin" ] && [ "$2" = "list" ]; then
              if [ -f "\(listCounter.path)" ]; then
                sleep 30
                exit 0
              fi
              touch "\(listCounter.path)"
              printf 'PLUGIN STATUS\\nctrlx@ctrlx installed 1.0.0\\nctrlx-hooks@ctrlx installed 1.0.0\\n'
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "marketplace" ] && [ "$3" = "add" ]; then
              touch "\(pluginEntered.path)"
              sleep 30
              exit 0
            fi
            exit 0
            """
            try Data(pluginScript.utf8).write(to: fakeCodex)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCodex.path)

            let cliEntered = root.appendingPathComponent("cli-entered")
            let fakeCLI = root.appendingPathComponent("fake-agy")
            let cliScript = """
            #!/bin/sh
            touch "\(cliEntered.path)"
            sleep 30
            """
            try Data(cliScript.utf8).write(to: fakeCLI)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)

            actor LiveCodexCore: AgentPluginMaintenance {
                let command: String
                let bundle: URL
                init(command: String, bundle: URL) {
                    self.command = command
                    self.bundle = bundle
                }

                func initialize(_: PluginEnv, host _: any PluginHost) { }
                func handleIngress(_: IngressFrame) -> PluginEvent? {
                    nil
                }

                func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
                func refreshProjects() { }
                func commandForLaunch(projectPath _: String) -> LaunchCommand? {
                    nil
                }

                func applySettings(_: Data) -> SettingsResult {
                    .applied
                }

                func shutdown() { }
                func install(configRoot: String?) async throws -> InstallResult {
                    try await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).install(configRoot: configRoot)
                }

                func reinstall(configRoot: String?) async throws -> PluginInstallStatus {
                    try await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).reinstall(configRoot: configRoot)
                }

                func uninstall(configRoot: String?) async throws {
                    try await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).uninstall(configRoot: configRoot)
                }

                func installStatus(configRoot: String?) async -> PluginInstallStatus {
                    await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).installStatus(configRoot: configRoot)
                }

                func bundledPluginVersion() async throws -> String {
                    try await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).bundledVersion()
                }
            }

            let coordinator = AgentMaintenanceCoordinator()
            let agyTarget = AgentCLIManagedInstallation(
                agent: .antigravity,
                launcherPath: InstallableAgentCLI.antigravity.nativePath(),
                binaryPath: fakeCLI.path,
                source: .nativeAntigravity(home: root.path)
            )
            let pluginCore = LiveCodexCore(command: fakeCodex.path, bundle: bundle)
            let pluginLocation = AgentPluginLocation(pluginID: "codex", configRoot: root.appendingPathComponent("codex-home").path)

            try await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[PreferencesService.self] = .inMemory()
                $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                $0[AgentPluginResourceClient.self] = .liveValue
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in
                        agent == .antigravity ? .available(path: agyTarget.launcherPath, version: "1.6.1") : .missing
                    },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .antigravity ? agyTarget : nil },
                    maintain: { _, _, _ in
                        _ = try await AgentCLIProcess.run(executable: fakeCLI.path, arguments: [], timeout: 60, output: { _ in })
                    },
                    latestVersion: { agent, _ in agent == .antigravity ? "1.6.2" : "0.0.0" }
                )
            } operation: {
                let cliService = AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    coordinator: coordinator,
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
                let pluginService = AgentPluginInstallations(reminders: .inMemory(channel: .plugin), coordinator: coordinator) { _ in pluginCore }

                cliService.start()
                await cliService.waitForOperation()
                await pluginService.refresh(pluginLocation)

                let agyUpdate = try #require(cliService.updates.first(where: { $0.agent == .antigravity }))
                cliService.startBannerUpdate(agyUpdate)
                pluginService.startUpdate(pluginLocation, fromBanner: true)

                for _ in 0..<200 {
                    if FileManager.default.fileExists(atPath: cliEntered.path), FileManager.default.fileExists(atPath: pluginEntered.path) {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(FileManager.default.fileExists(atPath: cliEntered.path))
                #expect(FileManager.default.fileExists(atPath: pluginEntered.path))

                // Mirror exact AppCoordinator.shutdown() order.
                let started = ContinuousClock.now
                pluginService.beginStopping()
                cliService.beginStopping()
                await cliService.stop()
                await pluginService.stop()
                let elapsed = started.duration(to: .now)

                #expect(elapsed < .seconds(5))
                #expect(!cliService.isBusy)
                #expect(!pluginService.isBusy(pluginLocation))

                let calls = ((try? String(contentsOf: pluginLog, encoding: .utf8)) ?? "")
                    .split(separator: "\n")
                    .map(String.init)
                #expect(calls.filter { $0.contains("plugin list") }.count == 1)
                #expect(!calls.contains { $0.contains("plugin add") })
            }
        }

        @Test("Mounting a Settings alias row during an active upgrade updates automatically upon completion without re-checking")
        func settingsAliasRowMountedDuringUpgradeUpdatesAutomaticallyWithoutRecheck() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-settings-alias-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let realDir = root.appendingPathComponent("real-codex")
            let linkDir = root.appendingPathComponent("link-codex")
            try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

            let core = ParallelCore(pluginID: "codex")
            let linkLoc = AgentPluginLocation(pluginID: "codex", configRoot: linkDir.path)
            let realLoc = AgentPluginLocation(pluginID: "codex", configRoot: realDir.path)
            await core.configure(root: linkDir.path, status: .installed(version: "1.0.0"), hold: true)
            await core.configure(root: realDir.path, status: .installed(version: "1.0.0"), hold: true)

            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { _ in core }
            // Startup deduplicates by canonical directory, registering only linkLoc.
            await service.checkAtStartup([linkLoc, realLoc])
            #expect(service.installations[realLoc] == nil)
            #expect(service.updates == [linkLoc])

            // Start upgrade from banner on linkLoc, then mount Settings row for realLoc while busy.
            service.startUpdate(linkLoc, fromBanner: true)
            for _ in 0..<100 where await !core.isActive(root: linkDir.path) {
                try await Task.sleep(for: .milliseconds(10))
            }

            let host = NSHostingView(rootView: BundledAgentPluginRow(
                installations: service,
                location: realLoc,
                folderPath: realDir.path,
                agentName: "Codex",
                onRemove: nil
            ).padding())
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 220), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            // Let .task(id: location) run while linkLoc is still updating.
            try await Task.sleep(for: .milliseconds(50))
            #expect(service.isBusy(realLoc))
            #expect(service.installation(for: realLoc).isBusy)

            // Finish upgrade without clicking Check on realLoc.
            await core.releaseAll()
            await service.waitForOperations()

            #expect(!service.isBusy(realLoc))
            #expect(service.installation(for: realLoc).status == .installed(version: "1.1.0"))
            #expect(service.installation(for: realLoc).bundledVersion == "1.1.0")
            #expect(await core.reinstallCount == 1)

            // Uninstall button only renders when status == .installed, and Update must be enabled.
            let uninstallButton = try await button("Uninstall", in: host)
            let updateButton = try await button("Update", in: host)
            #expect(isAccessibilityEnabled(updateButton))

            // Uninstalling through the alias row must preserve bundledVersion across canonical
            // siblings so Install stays enabled immediately without manual Check.
            #expect(press(uninstallButton))
            for _ in 0..<100 where service.installation(for: realLoc).lastChange != .uninstalled || service.isBusy(realLoc) {
                try await Task.sleep(for: .milliseconds(10))
            }
            await service.waitForOperations()
            #expect(service.installation(for: realLoc).status == .notInstalled)
            #expect(service.installation(for: linkLoc).status == .notInstalled)
            #expect(service.installation(for: realLoc).bundledVersion == "1.1.0")
            #expect(service.installation(for: linkLoc).bundledVersion == "1.1.0")
            let installButton = try await button("Install", in: host)
            #expect(isAccessibilityEnabled(installButton))

            // Reinstalling directly from Install works without clicking Check first.
            #expect(press(installButton))
            for _ in 0..<100 where service.installation(for: realLoc).lastChange != .installed || service.isBusy(realLoc) {
                try await Task.sleep(for: .milliseconds(10))
            }
            await service.waitForOperations()
            #expect(service.installation(for: realLoc).status == .installed(version: "1.1.0"))
            #expect(service.installation(for: linkLoc).status == .installed(version: "1.1.0"))
            #expect(await core.reinstallCount == 2)

            // Uninstalling via local RPC on a fresh un-keyed symlink alias must also preserve
            // bundledVersion across all canonical siblings.
            let link2Dir = root.appendingPathComponent("link2-codex")
            try FileManager.default.createSymbolicLink(at: link2Dir, withDestinationURL: realDir)
            let link2Loc = AgentPluginLocation(pluginID: "codex", configRoot: link2Dir.path)
            #expect(service.installations[link2Loc] == nil)
            let rpc = await AgentPluginCLIService.handle(
                .init(id: "alias-uninstall", method: "agentPlugin.uninstall", params: ["plugin_id": .string("codex"), "config_root": .string(link2Dir.path)]),
                installations: service
            )
            #expect(rpc.error == nil)
            #expect(rpc.result?["status"] == .string("not_installed"))
            #expect(rpc.result?["bundled_version"] == .string("1.1.0"))
            #expect(service.installation(for: link2Loc).bundledVersion == "1.1.0")
            #expect(service.installation(for: realLoc).bundledVersion == "1.1.0")
            #expect(service.installation(for: linkLoc).bundledVersion == "1.1.0")
            #expect(service.installation(for: linkLoc).status == .notInstalled)
            let reinstallButton = try await button("Install", in: host)
            #expect(isAccessibilityEnabled(reinstallButton))
        }

        @Test(
            "Stopping plugin installations terminates real Antigravity sidecar before follow-up install or uninstall commands start",
            arguments: ["install", "uninstall"]
        )
        func stopCancelsRealAntigravitySidecarBeforeMutatingCommand(operation: String) async throws {
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let pluginRoot = repoRoot.appendingPathComponent("plugins/antigravity")
            let skillsRoot = repoRoot.appendingPathComponent("plugin/ctrlx/skills")
            let manifestData = try Data(contentsOf: pluginRoot.appendingPathComponent("plugin.json"))
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: manifestData)

            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-stop-\(operation)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let stateDir = tmp.appendingPathComponent("state")
            let logDir = stateDir.appendingPathComponent("logs")
            let configDir = tmp.appendingPathComponent("gemini")
            let installedPlugin = tmp.appendingPathComponent("installed-ctrlx")
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: installedPlugin.appendingPathComponent("scripts"), withIntermediateDirectories: true)
            try Data("# CtrlX Antigravity hook\n".utf8).write(to: installedPlugin.appendingPathComponent("scripts/hook.py"))
            try Data((skillsRoot.path + "\n").utf8).write(to: stateDir.appendingPathComponent("session-skills-root"))

            let callsLog = tmp.appendingPathComponent("calls.log")
            let enteredMarker = tmp.appendingPathComponent("entered")
            let stopMarker = tmp.appendingPathComponent("stopped")
            let listCountFile = tmp.appendingPathComponent("list-count")
            let fakeAgy = tmp.appendingPathComponent("fake-agy")
            let installedJSON = #"[{"name":"ctrlx","version":"0.1.0","enabled":true,"path":"\#(installedPlugin.path)"}]"#
            let blockDuringList = operation == "uninstall" ? "1" : "0"
            let script = """
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then
              shift 2
            fi
            state="before_stop"
            if [ -f "\(stopMarker.path)" ]; then
              state="after_stop"
            fi
            printf '%s %s\\n' "$state" "$*" >> "\(callsLog.path)"
            if [ "$1" = "plugin" ] && [ "$2" = "list" ]; then
              count=0
              if [ -f "\(listCountFile.path)" ]; then
                count=$(cat "\(listCountFile.path)")
              fi
              count=$((count + 1))
              printf '%s' "$count" > "\(listCountFile.path)"
              if [ "\(blockDuringList)" = "1" ] && [ "$count" -ge 2 ]; then
                touch "\(enteredMarker.path)"
                sleep 0.75
              fi
              printf '%s\\n' '\(installedJSON)'
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "validate" ]; then
              touch "\(enteredMarker.path)"
              sleep 0.75
              exit 0
            fi
            exit 0
            """
            try Data(script.utf8).write(to: fakeAgy)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeAgy.path)

            let layout = PluginRootLayout(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                logDir: logDir,
                ingressSocketPath: stateDir.appendingPathComponent("ingress.sock").path,
                appVersion: "3.1.52"
            )
            let supervisor = SidecarSupervisor(manifest: manifest, layout: layout)
            let sidecarCore = SidecarPluginCore(manifest: manifest, layout: layout, supervisor: supervisor)
            let antigravityCore = AntigravityPluginCore(sidecar: sidecarCore, pluginVersion: manifest.version)
            let settingsData = try JSONSerialization.data(withJSONObject: ["command_path": fakeAgy.path])
            let env = PluginEnv(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                appVersion: "3.1.52",
                settings: settingsData,
                marketplaceSource: pluginRoot,
                otlpReceiverEndpoint: nil
            )
            let host = MockPluginHost()
            try await antigravityCore.initialize(env, host: host)

            let location = AgentPluginLocation(pluginID: "antigravity", configRoot: configDir.path)
            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { id in
                id == "antigravity" ? antigravityCore : nil
            }
            await service.refresh(location)
            #expect(service.installations[location]?.status == .installed(version: "0.1.0"))
            #expect(service.installations[location]?.bundledVersion == manifest.version)

            if operation == "install" {
                service.startUpdate(location, fromBanner: true)
            } else {
                service.startUninstall(location)
            }

            for _ in 0..<200 where !FileManager.default.fileExists(atPath: enteredMarker.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: enteredMarker.path))

            let started = ContinuousClock.now
            service.beginStopping()
            await service.stop()
            let elapsed = started.duration(to: .now)
            try Data("stopped\n".utf8).write(to: stopMarker)

            // Sidecar must already be stopped before stop() returns and before shutdown() runs.
            #expect(elapsed < .seconds(5))
            #expect(!service.isBusy(location))
            #expect(await supervisor.state() == .stopped)

            await antigravityCore.shutdown()
            // Wait past the fake CLI's 0.75s sleep to prove no surviving process launches follow-ups.
            try await Task.sleep(for: .milliseconds(950))

            let calls = ((try? String(contentsOf: callsLog, encoding: .utf8)) ?? "")
                .split(separator: "\n")
                .map(String.init)
            #expect(!calls.contains { $0.contains("plugin install") })
            #expect(!calls.contains { $0.contains("plugin uninstall") })
            #expect(!calls.contains { $0.hasPrefix("after_stop ") })
        }

        @Test(
            "Antigravity maintenance timeout retires the hung sidecar and automatically recovers for queued updates and session events",
            arguments: ["install", "uninstall"]
        )
        func antigravityMaintenanceTimeoutRetiresSidecarBeforeFollowUpMutation(operation: String) async throws {
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let pluginRoot = repoRoot.appendingPathComponent("plugins/antigravity")
            let skillsRoot = repoRoot.appendingPathComponent("plugin/ctrlx/skills")
            let manifestData = try Data(contentsOf: pluginRoot.appendingPathComponent("plugin.json"))
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: manifestData)

            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-timeout-\(operation)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let stateDir = tmp.appendingPathComponent("state")
            let logDir = stateDir.appendingPathComponent("logs")
            let dirA = tmp.appendingPathComponent("gemini-a")
            let dirB = tmp.appendingPathComponent("gemini-b")
            let installedPlugin = tmp.appendingPathComponent("installed-ctrlx")
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: installedPlugin.appendingPathComponent("scripts"), withIntermediateDirectories: true)
            try Data("# CtrlX Antigravity hook\n".utf8).write(to: installedPlugin.appendingPathComponent("scripts/hook.py"))
            try Data((skillsRoot.path + "\n").utf8).write(to: stateDir.appendingPathComponent("session-skills-root"))
            try Data("0.1.0\n".utf8).write(to: dirA.appendingPathComponent(".installed-version"))
            try Data("0.1.0\n".utf8).write(to: dirB.appendingPathComponent(".installed-version"))

            let callsLog = tmp.appendingPathComponent("calls.log")
            let enteredMarker = tmp.appendingPathComponent("entered")
            let stopMarker = tmp.appendingPathComponent("stopped")
            let listCountFile = tmp.appendingPathComponent("list-count-a")
            let fakeAgy = tmp.appendingPathComponent("fake-agy")
            let isUninstall = operation == "uninstall" ? "1" : "0"
            let script = """
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then
              root="$2"
              shift 2
            else
              root="${ANTIGRAVITY_GEMINI_DIR:-default}"
            fi
            state="before_stop"
            if [ -f "\(stopMarker.path)" ]; then
              state="after_stop"
            fi
            printf '%s|%s|%s\\n' "$state" "$root" "$*" >> "\(callsLog.path)"
            if [ "$1" = "plugin" ] && [ "$2" = "list" ]; then
              ver="0.1.0"
              if [ -f "$root/.installed-version" ]; then
                ver=$(cat "$root/.installed-version")
              fi
              if [ "$root" = "\(dirA.path)" ]; then
                count=0
                if [ -f "\(listCountFile.path)" ]; then
                  count=$(cat "\(listCountFile.path)")
                fi
                count=$((count + 1))
                printf '%s' "$count" > "\(listCountFile.path)"
                if [ "\(isUninstall)" = "1" ] && [ "$count" -eq 2 ]; then
                  touch "\(enteredMarker.path)"
                  sleep 1.4
                elif [ "\(isUninstall)" = "0" ] && [ "$count" -eq 3 ]; then
                  sleep 0.45
                fi
              fi
              printf '[{"name":"ctrlx","version":"%s","enabled":true,"path":"\(installedPlugin.path)"}]\\n' "$ver"
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "validate" ]; then
              if [ "$root" = "\(dirA.path)" ]; then
                touch "\(enteredMarker.path)"
                sleep 0.95
              fi
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
              printf '%s\\n' "\(manifest.version)" > "$root/.installed-version"
              exit 0
            fi
            exit 0
            """
            try Data(script.utf8).write(to: fakeAgy)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeAgy.path)

            let layout = PluginRootLayout(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                logDir: logDir,
                ingressSocketPath: stateDir.appendingPathComponent("ingress.sock").path,
                appVersion: "3.1.52"
            )
            let supervisor = SidecarSupervisor(manifest: manifest, layout: layout)
            let sidecarCore = SidecarPluginCore(
                manifest: manifest,
                layout: layout,
                supervisor: supervisor,
                maintenanceRequestTimeout: .milliseconds(900)
            )
            let antigravityCore = AntigravityPluginCore(sidecar: sidecarCore, pluginVersion: manifest.version)
            let settingsData = try JSONSerialization.data(withJSONObject: ["command_path": fakeAgy.path])
            let env = PluginEnv(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                appVersion: "3.1.52",
                settings: settingsData,
                marketplaceSource: pluginRoot,
                otlpReceiverEndpoint: nil
            )
            try await antigravityCore.initialize(env, host: MockPluginHost())

            let sessionStartFrame = IngressFrame(
                pluginID: "antigravity",
                context: ["TMUX_PANE": "%9"],
                payload: Data(#"{"hookEventName":"SessionStart","conversationId":"test-session","transcriptPath":"/tmp/test-session.jsonl"}"#.utf8)
            )
            let beforeEvent = await antigravityCore.handleIngress(sessionStartFrame)
            #expect(beforeEvent?.sessionID == "test-session")

            let locA = AgentPluginLocation(pluginID: "antigravity", configRoot: dirA.path)
            let locB = AgentPluginLocation(pluginID: "antigravity", configRoot: dirB.path)
            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { id in
                id == "antigravity" ? antigravityCore : nil
            }
            await service.checkAtStartup([locA, locB])
            #expect(service.installations[locA]?.status == .installed(version: "0.1.0"))
            #expect(service.installations[locB]?.status == .installed(version: "0.1.0"))

            if operation == "install" {
                service.startUpdate(locA, fromBanner: true)
            } else {
                service.startUninstall(locA)
            }
            // Queue fast dirB behind dirA before dirA times out.
            try await Task.sleep(for: .milliseconds(40))
            service.startUpdate(locB, fromBanner: true)

            for _ in 0..<200 where !FileManager.default.fileExists(atPath: enteredMarker.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: enteredMarker.path))

            // Let dirA time out and dirB finish on the automatically recovered sidecar.
            await service.waitForOperations()
            #expect(await supervisor.state() == .running)
            let errorMessage = try #require(service.installations[locA]?.error)
            #expect(errorMessage.contains("timed out"))
            #expect(service.installations[locA]?.status == .installed(version: "0.1.0"))
            #expect(service.bannerOutcomes[locB] == .succeeded(installedVersion: manifest.version))
            #expect(service.installations[locB]?.status == .installed(version: manifest.version))

            // Session event translation must keep working without re-enabling the plugin.
            let afterEvent = await antigravityCore.handleIngress(sessionStartFrame)
            #expect(afterEvent?.sessionID == "test-session")

            service.beginStopping()
            await service.stop()
            try Data("stopped\n".utf8).write(to: stopMarker)
            await antigravityCore.shutdown()
            #expect(await supervisor.state() == .stopped)

            // Wait past dirA's fake CLI sleep to confirm no surviving process launches follow-ups.
            try await Task.sleep(for: .milliseconds(1_100))

            let calls = ((try? String(contentsOf: callsLog, encoding: .utf8)) ?? "")
                .split(separator: "\n")
                .map(String.init)
            #expect(!calls.contains { $0.contains("|\(dirA.path)|plugin install") })
            #expect(!calls.contains { $0.contains("|\(dirA.path)|plugin uninstall") })
            #expect(calls.filter { $0.contains("|\(dirB.path)|plugin install") }.count == 1)
            #expect(!calls.contains { $0.hasPrefix("after_stop|") })
        }

        @Test(
            "Antigravity status checks from Settings, Check button, or local RPC serialize behind an active upgrade without timing it out",
            arguments: ["settings_refresh", "check_button", "local_rpc"]
        )
        func antigravityStatusCheckDuringUpgradeSerializesWithoutTimeout(trigger: String) async throws {
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let pluginRoot = repoRoot.appendingPathComponent("plugins/antigravity")
            let skillsRoot = repoRoot.appendingPathComponent("plugin/ctrlx/skills")
            let manifestData = try Data(contentsOf: pluginRoot.appendingPathComponent("plugin.json"))
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: manifestData)

            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-refresh-\(trigger)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let stateDir = tmp.appendingPathComponent("state")
            let logDir = stateDir.appendingPathComponent("logs")
            let dirA = tmp.appendingPathComponent("gemini-a")
            let dirB = tmp.appendingPathComponent("gemini-b")
            let installedPlugin = tmp.appendingPathComponent("installed-ctrlx")
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: installedPlugin.appendingPathComponent("scripts"), withIntermediateDirectories: true)
            try Data("# CtrlX Antigravity hook\n".utf8).write(to: installedPlugin.appendingPathComponent("scripts/hook.py"))
            try Data((skillsRoot.path + "\n").utf8).write(to: stateDir.appendingPathComponent("session-skills-root"))
            try Data("0.1.0\n".utf8).write(to: dirA.appendingPathComponent(".installed-version"))
            try Data("0.1.0\n".utf8).write(to: dirB.appendingPathComponent(".installed-version"))

            let callsLog = tmp.appendingPathComponent("calls.log")
            let dirAPrecheckMarker = tmp.appendingPathComponent("dir-a-precheck")
            let listCountA = tmp.appendingPathComponent("list-count-a")
            let listCountB = tmp.appendingPathComponent("list-count-b")
            let fakeAgy = tmp.appendingPathComponent("fake-agy")
            let script = """
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then
              root="$2"
              shift 2
            else
              root="${ANTIGRAVITY_GEMINI_DIR:-default}"
            fi
            printf '%s|%s\\n' "$root" "$*" >> "\(callsLog.path)"
            if [ "$1" = "plugin" ] && [ "$2" = "list" ]; then
              ver="0.1.0"
              if [ -f "$root/.installed-version" ]; then
                ver=$(cat "$root/.installed-version")
              fi
              if [ "$root" = "\(dirA.path)" ]; then
                count=0
                if [ -f "\(listCountA.path)" ]; then
                  count=$(cat "\(listCountA.path)")
                fi
                count=$((count + 1))
                printf '%s' "$count" > "\(listCountA.path)"
                if [ "$count" -eq 2 ]; then
                  touch "\(dirAPrecheckMarker.path)"
                  sleep 0.25
                fi
              elif [ "$root" = "\(dirB.path)" ]; then
                count=0
                if [ -f "\(listCountB.path)" ]; then
                  count=$(cat "\(listCountB.path)")
                fi
                count=$((count + 1))
                printf '%s' "$count" > "\(listCountB.path)"
                if [ "$count" -ge 2 ]; then
                  sleep 1.15
                fi
              fi
              printf '[{"name":"ctrlx","version":"%s","enabled":true,"path":"\(installedPlugin.path)"}]\\n' "$ver"
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "validate" ]; then
              sleep 1.15
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
              printf '%s\\n' "\(manifest.version)" > "$root/.installed-version"
              exit 0
            fi
            exit 0
            """
            try Data(script.utf8).write(to: fakeAgy)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeAgy.path)

            let layout = PluginRootLayout(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                logDir: logDir,
                ingressSocketPath: stateDir.appendingPathComponent("ingress.sock").path,
                appVersion: "3.1.52"
            )
            let supervisor = SidecarSupervisor(manifest: manifest, layout: layout)
            // Single install (~1.2s) fits in 2s; an interleaved 1.15s status check for dirB would exceed 2s.
            let sidecarCore = SidecarPluginCore(
                manifest: manifest,
                layout: layout,
                supervisor: supervisor,
                maintenanceRequestTimeout: .seconds(2)
            )
            let antigravityCore = AntigravityPluginCore(sidecar: sidecarCore, pluginVersion: manifest.version)
            let settingsData = try JSONSerialization.data(withJSONObject: ["command_path": fakeAgy.path])
            let env = PluginEnv(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                appVersion: "3.1.52",
                settings: settingsData,
                marketplaceSource: pluginRoot,
                otlpReceiverEndpoint: nil
            )
            try await antigravityCore.initialize(env, host: MockPluginHost())

            let codexCore = ParallelCore(pluginID: "codex")
            let locA = AgentPluginLocation(pluginID: "antigravity", configRoot: dirA.path)
            let locB = AgentPluginLocation(pluginID: "antigravity", configRoot: dirB.path)
            let locCodex = AgentPluginLocation(pluginID: "codex", configRoot: "/isolated/codex-refresh-concurrent")
            await codexCore.configure(root: "/isolated/codex-refresh-concurrent", status: .installed(version: "1.0.0"), hold: true)

            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { id in
                switch id {
                case "antigravity": antigravityCore
                case "codex": codexCore
                default: nil
                }
            }
            await service.checkAtStartup([locA, locB, locCodex])
            #expect(Set(service.updates) == [locA, locB, locCodex])

            service.startUpdate(locA, fromBanner: true)
            service.startUpdate(locCodex, fromBanner: true)

            for _ in 0..<200 where !FileManager.default.fileExists(atPath: dirAPrecheckMarker.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: dirAPrecheckMarker.path))

            var rpcTask: Task<JSONRPCResponse, Never>?
            var refreshTask: Task<Void, Never>?
            switch trigger {
            case "settings_refresh":
                refreshTask = Task { await service.refresh(locB) }
            case "check_button":
                service.startRefresh(locB)
            default:
                rpcTask = Task {
                    await AgentPluginCLIService.handle(
                        .init(id: "status-b", method: "agentPlugin.status", params: ["plugin_id": .string("antigravity"), "config_root": .string(dirB.path)]),
                        installations: service
                    )
                }
            }

            // Codex must continue running concurrently while Antigravity serializes locB's check behind locA's upgrade.
            for _ in 0..<100 where await !codexCore.isActive(root: "/isolated/codex-refresh-concurrent") {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await codexCore.isActive(root: "/isolated/codex-refresh-concurrent"))
            await codexCore.releaseAll()

            await refreshTask?.value
            let rpcResponse = await rpcTask?.value
            await service.waitForOperations()
            await antigravityCore.shutdown()

            #expect(service.bannerOutcomes[locA] == .succeeded(installedVersion: manifest.version))
            #expect(service.installations[locA]?.status == .installed(version: manifest.version))
            #expect(service.installations[locB]?.status == .installed(version: "0.1.0"))
            #expect(service.bannerOutcomes[locCodex] == .succeeded(installedVersion: "1.1.0"))
            if trigger == "local_rpc" {
                let response = try #require(rpcResponse)
                #expect(response.error == nil)
                #expect(response.result?["status"] == .string("installed"))
            }

            let calls = ((try? String(contentsOf: callsLog, encoding: .utf8)) ?? "")
                .split(separator: "\n")
                .map(String.init)
            #expect(calls.filter { $0.hasPrefix("\(dirA.path)|plugin install ") }.count == 1)
        }

        @Test(
            "AppCoordinator default-root status check used by Settings form serializes behind an active Antigravity upgrade without timing it out",
            arguments: [true, false]
        )
        func appCoordinatorPluginInstallStatusSerializesBehindActiveAntigravityUpgrade(sharesCoordinator: Bool) async throws {
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let pluginRoot = repoRoot.appendingPathComponent("plugins/antigravity")
            let skillsRoot = repoRoot.appendingPathComponent("plugin/ctrlx/skills")
            let manifestData = try Data(contentsOf: pluginRoot.appendingPathComponent("plugin.json"))
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: manifestData)

            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-form-status-\(sharesCoordinator)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let stateDir = tmp.appendingPathComponent("state")
            let logDir = stateDir.appendingPathComponent("logs")
            let dirA = tmp.appendingPathComponent("gemini-custom")
            let installedPlugin = tmp.appendingPathComponent("installed-ctrlx")
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: installedPlugin.appendingPathComponent("scripts"), withIntermediateDirectories: true)
            try Data("# CtrlX Antigravity hook\n".utf8).write(to: installedPlugin.appendingPathComponent("scripts/hook.py"))
            try Data((skillsRoot.path + "\n").utf8).write(to: stateDir.appendingPathComponent("session-skills-root"))
            try Data("0.1.0\n".utf8).write(to: dirA.appendingPathComponent(".installed-version"))

            let callsLog = tmp.appendingPathComponent("calls.log")
            let dirAPrecheckMarker = tmp.appendingPathComponent("dir-a-precheck")
            let listCountA = tmp.appendingPathComponent("list-count-a")
            let fakeAgy = tmp.appendingPathComponent("fake-agy")
            let script = """
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then
              root="$2"
              shift 2
            else
              root="${ANTIGRAVITY_GEMINI_DIR:-default}"
            fi
            printf '%s|%s\\n' "$root" "$*" >> "\(callsLog.path)"
            if [ "$1" = "plugin" ] && [ "$2" = "list" ]; then
              ver="0.1.0"
              if [ "$root" != "default" ] && [ -f "$root/.installed-version" ]; then
                ver=$(cat "$root/.installed-version")
              fi
              if [ "$root" = "\(dirA.path)" ]; then
                count=0
                if [ -f "\(listCountA.path)" ]; then
                  count=$(cat "\(listCountA.path)")
                fi
                count=$((count + 1))
                printf '%s' "$count" > "\(listCountA.path)"
                if [ "$count" -eq 2 ]; then
                  touch "\(dirAPrecheckMarker.path)"
                  sleep 0.25
                fi
              else
                sleep 1.15
              fi
              printf '[{"name":"ctrlx","version":"%s","enabled":true,"path":"\(installedPlugin.path)"}]\\n' "$ver"
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "validate" ]; then
              sleep 1.15
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
              printf '%s\\n' "\(manifest.version)" > "$root/.installed-version"
              exit 0
            fi
            exit 0
            """
            try Data(script.utf8).write(to: fakeAgy)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeAgy.path)

            let layout = PluginRootLayout(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                logDir: logDir,
                ingressSocketPath: stateDir.appendingPathComponent("ingress.sock").path,
                appVersion: "3.1.52"
            )
            let supervisor = SidecarSupervisor(manifest: manifest, layout: layout)
            let sidecarCore = SidecarPluginCore(
                manifest: manifest,
                layout: layout,
                supervisor: supervisor,
                maintenanceRequestTimeout: .seconds(2)
            )
            let antigravityCore = AntigravityPluginCore(sidecar: sidecarCore, pluginVersion: manifest.version)
            let settingsData = try JSONSerialization.data(withJSONObject: ["command_path": fakeAgy.path])
            let env = PluginEnv(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                appVersion: "3.1.52",
                settings: settingsData,
                marketplaceSource: pluginRoot,
                otlpReceiverEndpoint: nil
            )
            try await antigravityCore.initialize(env, host: MockPluginHost())

            let appCoordinator = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            } operation: {
                AppCoordinator()
            }
            let registry = PluginRegistry()
            registry.installCoreForTesting("antigravity", core: antigravityCore)
            appCoordinator.pluginRegistry = registry

            let codexCore = ParallelCore(pluginID: "codex")
            let locA = AgentPluginLocation(pluginID: "antigravity", configRoot: dirA.path)
            let locCodex = AgentPluginLocation(pluginID: "codex", configRoot: "/isolated/codex-form-concurrent")
            await codexCore.configure(root: "/isolated/codex-form-concurrent", status: .installed(version: "1.0.0"), hold: true)

            let service = AgentPluginInstallations(
                reminders: .inMemory(channel: .plugin),
                coordinator: sharesCoordinator ? appCoordinator.agentMaintenanceCoordinator : AgentMaintenanceCoordinator()
            ) { id in
                switch id {
                case "antigravity": antigravityCore
                case "codex": codexCore
                default: nil
                }
            }
            await service.checkAtStartup([locA, locCodex])
            #expect(Set(service.updates) == [locA, locCodex])

            service.startUpdate(locA, fromBanner: true)
            service.startUpdate(locCodex, fromBanner: true)

            for _ in 0..<200 where !FileManager.default.fileExists(atPath: dirAPrecheckMarker.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: dirAPrecheckMarker.path))

            // Mirror AgentsSettingsView.loadSettings() querying the default root with configRoot: nil.
            let formStatusTask = Task {
                await appCoordinator.pluginInstallStatus(id: "antigravity", configRoot: nil)
            }

            // Codex must continue running concurrently while Antigravity serializes the form query.
            for _ in 0..<100 where await !codexCore.isActive(root: "/isolated/codex-form-concurrent") {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await codexCore.isActive(root: "/isolated/codex-form-concurrent"))
            await codexCore.releaseAll()

            let defaultStatus = await formStatusTask.value
            await service.waitForOperations()
            await antigravityCore.shutdown()

            #expect(defaultStatus == .installed(version: "0.1.0"))
            #expect(service.bannerOutcomes[locA] == .succeeded(installedVersion: manifest.version))
            #expect(service.installations[locA]?.status == .installed(version: manifest.version))
            #expect(service.bannerOutcomes[locCodex] == .succeeded(installedVersion: "1.1.0"))

            let calls = ((try? String(contentsOf: callsLog, encoding: .utf8)) ?? "")
                .split(separator: "\n")
                .map(String.init)
            #expect(calls.filter { $0.hasPrefix("\(dirA.path)|plugin install ") }.count == 1)
        }

        @Test("Saving a new Antigravity CLI path during an install timeout applies to the recovered sidecar and rolls back when unavailable")
        func savingNewAntigravityCommandDuringInstallTimeoutAppliesToRecoveredSidecar() async throws {
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let pluginRoot = repoRoot.appendingPathComponent("plugins/antigravity")
            let skillsRoot = repoRoot.appendingPathComponent("plugin/ctrlx/skills")
            let manifestData = try Data(contentsOf: pluginRoot.appendingPathComponent("plugin.json"))
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: manifestData)

            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-settings-timeout-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let stateRoot = tmp.appendingPathComponent("ctrlx-state")
            let paths = CtrlxPaths(stateRootOverride: stateRoot)
            paths.ensureBaseDirectories()

            let stateDir = tmp.appendingPathComponent("plugin-state")
            let logDir = stateDir.appendingPathComponent("logs")
            let dirA = tmp.appendingPathComponent("gemini-a")
            let dirB = tmp.appendingPathComponent("gemini-b")
            let installedPlugin = tmp.appendingPathComponent("installed-ctrlx")
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: installedPlugin.appendingPathComponent("scripts"), withIntermediateDirectories: true)
            try Data("# CtrlX Antigravity hook\n".utf8).write(to: installedPlugin.appendingPathComponent("scripts/hook.py"))
            try Data((skillsRoot.path + "\n").utf8).write(to: stateDir.appendingPathComponent("session-skills-root"))
            try Data("0.1.0\n".utf8).write(to: dirA.appendingPathComponent(".installed-version"))
            try Data("0.1.0\n".utf8).write(to: dirB.appendingPathComponent(".installed-version"))

            let callsLog = tmp.appendingPathComponent("calls.log")
            let validateEntered = tmp.appendingPathComponent("validate-entered")
            let listCountA = tmp.appendingPathComponent("list-count-a")
            let oldAgy = tmp.appendingPathComponent("old-agy")
            let newAgy = tmp.appendingPathComponent("new-agy")

            let oldScript = """
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then
              root="$2"
              shift 2
            else
              root="${ANTIGRAVITY_GEMINI_DIR:-default}"
            fi
            printf 'old|%s|%s\\n' "$root" "$*" >> "\(callsLog.path)"
            if [ "$1" = "plugin" ] && [ "$2" = "list" ]; then
              ver="0.1.0"
              if [ -f "$root/.installed-version" ]; then
                ver=$(cat "$root/.installed-version")
              fi
              if [ "$root" = "\(dirA.path)" ]; then
                count=0
                if [ -f "\(listCountA.path)" ]; then
                  count=$(cat "\(listCountA.path)")
                fi
                count=$((count + 1))
                printf '%s' "$count" > "\(listCountA.path)"
                if [ "$count" -eq 3 ]; then
                  sleep 0.45
                fi
              fi
              printf '[{"name":"ctrlx","version":"%s","enabled":true,"path":"\(installedPlugin.path)"}]\\n' "$ver"
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "validate" ]; then
              if [ "$root" = "\(dirA.path)" ]; then
                touch "\(validateEntered.path)"
                sleep 0.95
              fi
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
              printf '%s\\n' "\(manifest.version)" > "$root/.installed-version"
              exit 0
            fi
            exit 0
            """
            let newScript = """
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then
              root="$2"
              shift 2
            else
              root="${ANTIGRAVITY_GEMINI_DIR:-default}"
            fi
            printf 'new|%s|%s\\n' "$root" "$*" >> "\(callsLog.path)"
            if [ "$1" = "plugin" ] && [ "$2" = "list" ]; then
              ver="0.1.0"
              if [ -f "$root/.installed-version" ]; then
                ver=$(cat "$root/.installed-version")
              fi
              printf '[{"name":"ctrlx","version":"%s","enabled":true,"path":"\(installedPlugin.path)"}]\\n' "$ver"
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
              printf '%s\\n' "\(manifest.version)" > "$root/.installed-version"
              exit 0
            fi
            exit 0
            """
            try Data(oldScript.utf8).write(to: oldAgy)
            try Data(newScript.utf8).write(to: newAgy)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: oldAgy.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: newAgy.path)

            let layout = PluginRootLayout(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                logDir: logDir,
                ingressSocketPath: stateDir.appendingPathComponent("ingress.sock").path,
                appVersion: "3.1.52"
            )
            let supervisor = SidecarSupervisor(manifest: manifest, layout: layout)
            let sidecarCore = SidecarPluginCore(
                manifest: manifest,
                layout: layout,
                supervisor: supervisor,
                maintenanceRequestTimeout: .milliseconds(900)
            )
            let antigravityCore = AntigravityPluginCore(sidecar: sidecarCore, pluginVersion: manifest.version)
            let initialSettings = try JSONSerialization.data(withJSONObject: ["command_path": oldAgy.path])
            let updatedSettings = try JSONSerialization.data(withJSONObject: ["command_path": newAgy.path])
            let env = PluginEnv(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                appVersion: "3.1.52",
                settings: initialSettings,
                marketplaceSource: pluginRoot,
                otlpReceiverEndpoint: nil
            )
            try await antigravityCore.initialize(env, host: MockPluginHost())

            let appCoordinator = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            } operation: {
                AppCoordinator()
            }
            appCoordinator.ctrlxPaths = paths
            let registry = PluginRegistry()
            registry.installCoreForTesting("antigravity", core: antigravityCore)
            appCoordinator.pluginRegistry = registry
            #expect(await appCoordinator.setPluginSettings(id: "antigravity", initialSettings) == nil)

            let locA = AgentPluginLocation(pluginID: "antigravity", configRoot: dirA.path)
            let locB = AgentPluginLocation(pluginID: "antigravity", configRoot: dirB.path)
            let service = AgentPluginInstallations(
                reminders: .inMemory(channel: .plugin),
                coordinator: appCoordinator.agentMaintenanceCoordinator
            ) { id in
                id == "antigravity" ? antigravityCore : nil
            }
            await service.checkAtStartup([locA, locB])
            #expect(service.installations[locA]?.status == .installed(version: "0.1.0"))
            #expect(service.installations[locB]?.status == .installed(version: "0.1.0"))

            service.startUpdate(locA, fromBanner: true)
            for _ in 0..<200 where !FileManager.default.fileExists(atPath: validateEntered.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: validateEntered.path))

            // Save the new CLI path while dirA is validating and about to time out.
            let saveTask = Task {
                await appCoordinator.setPluginSettings(id: "antigravity", updatedSettings)
            }

            await service.waitForOperations()
            let saveError = await saveTask.value
            #expect(saveError == nil)
            #expect(await supervisor.state() == .running)
            let errorMessage = try #require(service.installations[locA]?.error)
            #expect(errorMessage.contains("timed out"))

            let savedCommand = SidecarPluginSettings.decode(from: appCoordinator.pluginSettingsData(id: "antigravity")).commandPath
            #expect(savedCommand == newAgy.path)

            // Upgrading dirB after recovery must invoke newAgy rather than oldAgy.
            service.startUpdate(locB, fromBanner: true)
            await service.waitForOperations()
            #expect(service.bannerOutcomes[locB] == .succeeded(installedVersion: manifest.version))

            let calls = ((try? String(contentsOf: callsLog, encoding: .utf8)) ?? "")
                .split(separator: "\n")
                .map(String.init)
            #expect(!calls.contains { $0.contains("|\(dirA.path)|plugin install") })
            #expect(calls.filter { $0.hasPrefix("new|\(dirB.path)|plugin validate ") }.count == 1)
            #expect(calls.filter { $0.hasPrefix("new|\(dirB.path)|plugin install ") }.count == 1)
            #expect(!calls.contains { $0.hasPrefix("old|\(dirB.path)|plugin validate ") })
            #expect(!calls.contains { $0.hasPrefix("old|\(dirB.path)|plugin install ") })

            // When the sidecar is stopped/unavailable, setPluginSettings must fail and roll back.
            await antigravityCore.shutdown()
            let fallbackSettings = try JSONSerialization.data(withJSONObject: ["command_path": "/tmp/rolled-back-agy"])
            let unavailableError = await appCoordinator.setPluginSettings(id: "antigravity", fallbackSettings)
            #expect(unavailableError != nil)
            let rolledBackCommand = SidecarPluginSettings.decode(from: appCoordinator.pluginSettingsData(id: "antigravity")).commandPath
            #expect(rolledBackCommand == newAgy.path)
        }

        @Test("Leaving Settings while an Antigravity status check is in flight queues the subsequent banner update without timing out")
        func dismissingSettingsDuringInFlightAntigravityStatusCheckDoesNotTimeoutBannerUpdate() async throws {
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let pluginRoot = repoRoot.appendingPathComponent("plugins/antigravity")
            let skillsRoot = repoRoot.appendingPathComponent("plugin/ctrlx/skills")
            let manifestData = try Data(contentsOf: pluginRoot.appendingPathComponent("plugin.json"))
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: manifestData)

            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-dismiss-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let stateDir = tmp.appendingPathComponent("state")
            let logDir = stateDir.appendingPathComponent("logs")
            let configDir = tmp.appendingPathComponent("gemini-default")
            let installedPlugin = tmp.appendingPathComponent("installed-ctrlx")
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: installedPlugin.appendingPathComponent("scripts"), withIntermediateDirectories: true)
            try Data("# CtrlX Antigravity hook\n".utf8).write(to: installedPlugin.appendingPathComponent("scripts/hook.py"))
            try Data((skillsRoot.path + "\n").utf8).write(to: stateDir.appendingPathComponent("session-skills-root"))
            try Data("0.1.0\n".utf8).write(to: configDir.appendingPathComponent(".installed-version"))

            let callsLog = tmp.appendingPathComponent("calls.log")
            let listEnteredMarker = tmp.appendingPathComponent("list-entered")
            let listCountFile = tmp.appendingPathComponent("list-count")
            let fakeAgy = tmp.appendingPathComponent("fake-agy")
            let script = """
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then
              shift 2
            fi
            printf '%s\\n' "$*" >> "\(callsLog.path)"
            if [ "$1" = "plugin" ] && [ "$2" = "list" ]; then
              ver="0.1.0"
              if [ -f "\(configDir.path)/.installed-version" ]; then
                ver=$(cat "\(configDir.path)/.installed-version")
              fi
              count=0
              if [ -f "\(listCountFile.path)" ]; then
                count=$(cat "\(listCountFile.path)")
              fi
              count=$((count + 1))
              printf '%s' "$count" > "\(listCountFile.path)"
              if [ "$count" -eq 2 ]; then
                touch "\(listEnteredMarker.path)"
              fi
              if [ "$count" -ge 2 ] && [ "$ver" = "0.1.0" ]; then
                sleep 1.4
              fi
              printf '[{"name":"ctrlx","version":"%s","enabled":true,"path":"\(installedPlugin.path)"}]\\n' "$ver"
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "validate" ]; then
              sleep 0.7
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
              printf '%s\\n' "\(manifest.version)" > "\(configDir.path)/.installed-version"
              exit 0
            fi
            exit 0
            """
            try Data(script.utf8).write(to: fakeAgy)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeAgy.path)

            let layout = PluginRootLayout(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                logDir: logDir,
                ingressSocketPath: stateDir.appendingPathComponent("ingress.sock").path,
                appVersion: "3.1.52"
            )
            let supervisor = SidecarSupervisor(manifest: manifest, layout: layout)
            // Single list (1.4s) and single install (1.4s + 0.7s = 2.1s) each fit in 2.5s;
            // overlapping a cancelled 1.4s list with the next 1.4s precheck (2.8s) would time out.
            let sidecarCore = SidecarPluginCore(
                manifest: manifest,
                layout: layout,
                supervisor: supervisor,
                maintenanceRequestTimeout: .milliseconds(2_500)
            )
            let antigravityCore = AntigravityPluginCore(sidecar: sidecarCore, pluginVersion: manifest.version)
            let settingsData = try JSONSerialization.data(withJSONObject: ["command_path": fakeAgy.path])
            let env = PluginEnv(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                appVersion: "3.1.52",
                settings: settingsData,
                marketplaceSource: pluginRoot,
                otlpReceiverEndpoint: nil
            )
            try await antigravityCore.initialize(env, host: MockPluginHost())

            let appCoordinator = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            } operation: {
                AppCoordinator()
            }
            let registry = PluginRegistry()
            registry.installCoreForTesting("antigravity", core: antigravityCore)
            appCoordinator.pluginRegistry = registry

            let codexCore = ParallelCore(pluginID: "codex")
            let locAgy = AgentPluginLocation(pluginID: "antigravity", configRoot: configDir.path)
            let locCodex = AgentPluginLocation(pluginID: "codex", configRoot: "/isolated/codex-dismiss-concurrent")
            await codexCore.configure(root: "/isolated/codex-dismiss-concurrent", status: .installed(version: "1.0.0"), hold: true)

            let service = AgentPluginInstallations(
                reminders: .inMemory(channel: .plugin),
                coordinator: appCoordinator.agentMaintenanceCoordinator
            ) { id in
                switch id {
                case "antigravity": antigravityCore
                case "codex": codexCore
                default: nil
                }
            }
            await service.checkAtStartup([locAgy, locCodex])
            #expect(Set(service.updates) == [locAgy, locCodex])

            // Simulate opening Settings: row refresh dispatches to CLI, form default-root check queues behind it.
            let rowRefreshTask = Task { await service.refresh(locAgy) }
            for _ in 0..<200 where !FileManager.default.fileExists(atPath: listEnteredMarker.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: listEnteredMarker.path))
            let formStatusTask = Task { await appCoordinator.pluginInstallStatus(id: "antigravity", configRoot: nil) }
            try await Task.sleep(for: .milliseconds(30))

            // Simulate leaving Settings: both view tasks cancel promptly without blocking on the 1.4s CLI query.
            let cancelStart = ContinuousClock.now
            rowRefreshTask.cancel()
            formStatusTask.cancel()
            await rowRefreshTask.value
            _ = await formStatusTask.value
            #expect(cancelStart.duration(to: .now) < .seconds(1))
            #expect(!service.isBusy(locAgy))
            #expect(service.updates.contains(locAgy))

            // Immediately click Update on the banner for Antigravity and Codex.
            service.startUpdate(locAgy, fromBanner: true)
            service.startUpdate(locCodex, fromBanner: true)

            // Codex must run in parallel while Antigravity waits for its draining status check.
            for _ in 0..<100 where await !codexCore.isActive(root: "/isolated/codex-dismiss-concurrent") {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await codexCore.isActive(root: "/isolated/codex-dismiss-concurrent"))
            await codexCore.releaseAll()

            await service.waitForOperations()
            #expect(service.bannerOutcomes[locAgy] == .succeeded(installedVersion: manifest.version))
            #expect(service.installations[locAgy]?.status == .installed(version: manifest.version))
            #expect(service.bannerOutcomes[locCodex] == .succeeded(installedVersion: "1.1.0"))

            let calls = ((try? String(contentsOf: callsLog, encoding: .utf8)) ?? "")
                .split(separator: "\n")
                .map(String.init)
            #expect(calls.filter { $0.hasPrefix("plugin install ") }.count == 1)
            // 6 list calls: startup + in-flight row refresh + synchronizePlugin before + handle_install + after + final status.
            // The queued formStatusTask must have cancelled before ever invoking the CLI.
            #expect(calls.filter { $0.hasPrefix("plugin list ") }.count == 6)

            // Also verify Host shutdown terminates cleanly while a cancelled slow status check is draining.
            try Data("0.1.0\n".utf8).write(to: configDir.appendingPathComponent(".installed-version"))
            let drainingTask = Task { await antigravityCore.installStatus(configRoot: configDir.path) }
            try await Task.sleep(for: .milliseconds(80))
            drainingTask.cancel()
            _ = await drainingTask.value
            let shutdownStart = ContinuousClock.now
            await antigravityCore.shutdown()
            #expect(shutdownStart.duration(to: .now) < .seconds(2))
            #expect(await supervisor.state() == .stopped)
        }

        @Test("Upgrading two Antigravity config roots queues cleanly without timing out while other agents still run in parallel")
        func parallelAntigravityConfigRootsQueueWithoutTimeoutWhileOtherAgentsRunConcurrently() async throws {
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let pluginRoot = repoRoot.appendingPathComponent("plugins/antigravity")
            let skillsRoot = repoRoot.appendingPathComponent("plugin/ctrlx/skills")
            let manifestData = try Data(contentsOf: pluginRoot.appendingPathComponent("plugin.json"))
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: manifestData)

            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-multi-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let stateDir = tmp.appendingPathComponent("state")
            let logDir = stateDir.appendingPathComponent("logs")
            let dirA = tmp.appendingPathComponent("gemini-a")
            let dirB = tmp.appendingPathComponent("gemini-b")
            let installedPlugin = tmp.appendingPathComponent("installed-ctrlx")
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: installedPlugin.appendingPathComponent("scripts"), withIntermediateDirectories: true)
            try Data("# CtrlX Antigravity hook\n".utf8).write(to: installedPlugin.appendingPathComponent("scripts/hook.py"))
            try Data((skillsRoot.path + "\n").utf8).write(to: stateDir.appendingPathComponent("session-skills-root"))
            try Data("0.1.0\n".utf8).write(to: dirA.appendingPathComponent(".installed-version"))
            try Data("0.1.0\n".utf8).write(to: dirB.appendingPathComponent(".installed-version"))

            let callsLog = tmp.appendingPathComponent("calls.log")
            let fakeAgy = tmp.appendingPathComponent("fake-agy")
            let script = """
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then
              root="$2"
              shift 2
            else
              root="${ANTIGRAVITY_GEMINI_DIR:-default}"
            fi
            printf '%s|%s\\n' "$root" "$*" >> "\(callsLog.path)"
            if [ "$1" = "plugin" ] && [ "$2" = "list" ]; then
              sleep 0.1
              ver="0.1.0"
              if [ -f "$root/.installed-version" ]; then
                ver=$(cat "$root/.installed-version")
              fi
              printf '[{"name":"ctrlx","version":"%s","enabled":true,"path":"\(installedPlugin.path)"}]\\n' "$ver"
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "validate" ]; then
              sleep 1.15
              exit 0
            fi
            if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
              printf '%s\\n' "\(manifest.version)" > "$root/.installed-version"
              exit 0
            fi
            exit 0
            """
            try Data(script.utf8).write(to: fakeAgy)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeAgy.path)

            let layout = PluginRootLayout(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                logDir: logDir,
                ingressSocketPath: stateDir.appendingPathComponent("ingress.sock").path,
                appVersion: "3.1.52"
            )
            let supervisor = SidecarSupervisor(manifest: manifest, layout: layout)
            // Single dir (~1.25s) fits inside the 2s RPC budget; two unserialized dirs (~2.5s) would time out.
            let sidecarCore = SidecarPluginCore(
                manifest: manifest,
                layout: layout,
                supervisor: supervisor,
                maintenanceRequestTimeout: .seconds(2)
            )
            let antigravityCore = AntigravityPluginCore(sidecar: sidecarCore, pluginVersion: manifest.version)
            let settingsData = try JSONSerialization.data(withJSONObject: ["command_path": fakeAgy.path])
            let env = PluginEnv(
                pluginRoot: pluginRoot,
                stateDir: stateDir,
                appVersion: "3.1.52",
                settings: settingsData,
                marketplaceSource: pluginRoot,
                otlpReceiverEndpoint: nil
            )
            try await antigravityCore.initialize(env, host: MockPluginHost())

            let codexCore = ParallelCore(pluginID: "codex")
            let locA = AgentPluginLocation(pluginID: "antigravity", configRoot: dirA.path)
            let locB = AgentPluginLocation(pluginID: "antigravity", configRoot: dirB.path)
            let locCodex = AgentPluginLocation(pluginID: "codex", configRoot: "/isolated/codex-concurrent")
            await codexCore.configure(root: "/isolated/codex-concurrent", status: .installed(version: "1.0.0"), hold: true)

            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { id in
                switch id {
                case "antigravity": antigravityCore
                case "codex": codexCore
                default: nil
                }
            }
            await service.checkAtStartup([locA, locB, locCodex])
            #expect(Set(service.updates) == [locA, locB, locCodex])

            service.startUpdate(locA, fromBanner: true)
            try await Task.sleep(for: .milliseconds(50))
            service.startUpdate(locB, fromBanner: true)
            service.startUpdate(locCodex, fromBanner: true)

            // Codex must still execute in parallel while Antigravity serializes its two config roots.
            for _ in 0..<100 where await !codexCore.isActive(root: "/isolated/codex-concurrent") {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await codexCore.isActive(root: "/isolated/codex-concurrent"))
            #expect(service.isBusy(locA))
            #expect(service.isBusy(locB))
            await codexCore.releaseAll()

            await service.waitForOperations()
            await antigravityCore.shutdown()

            #expect(service.bannerOutcomes[locA] == .succeeded(installedVersion: manifest.version))
            #expect(service.bannerOutcomes[locB] == .succeeded(installedVersion: manifest.version))
            #expect(service.bannerOutcomes[locCodex] == .succeeded(installedVersion: "1.1.0"))

            let calls = ((try? String(contentsOf: callsLog, encoding: .utf8)) ?? "")
                .split(separator: "\n")
                .map(String.init)
            #expect(calls.filter { $0.hasPrefix("\(dirA.path)|plugin install ") }.count == 1)
            #expect(calls.filter { $0.hasPrefix("\(dirB.path)|plugin install ") }.count == 1)
        }

        @Test(
            "Local RPC plugin mutations queued behind a CLI update cancel cleanly on stop and succeed when the CLI finishes normally",
            arguments: ["agentPlugin.reinstall", "agentPlugin.install", "agentPlugin.uninstall"]
        )
        func queuedLocalRPCPluginMutationsCancelOnStopAndSucceedNormally(method: String) async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-rpc-stop-\(method)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let bundle = root.appendingPathComponent("bundle")
            let skillsManifest = bundle.appendingPathComponent("ctrlx/.codex-plugin/plugin.json")
            let hooksManifest = bundle.appendingPathComponent("ctrlx-hooks/.codex-plugin/plugin.json")
            try FileManager.default.createDirectory(at: skillsManifest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: hooksManifest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"name":"ctrlx","version":"1.1.0"}"#.utf8).write(to: skillsManifest)
            try Data(#"{"name":"ctrlx-hooks","version":"1.1.0"}"#.utf8).write(to: hooksManifest)

            let configRoot = root.appendingPathComponent("codex-home")
            try FileManager.default.createDirectory(at: configRoot, withIntermediateDirectories: true)
            let cliEntered = root.appendingPathComponent("cli-entered")
            let fakeCLI = root.appendingPathComponent("fake-codex-cli")
            let pluginLog = root.appendingPathComponent("plugin-calls.log")
            let fakePluginCLI = root.appendingPathComponent("fake-codex-plugin")

            try Data("""
            #!/bin/sh
            touch "\(cliEntered.path)"
            sleep 30
            exit 0
            """.utf8).write(to: fakeCLI)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)

            try Data("""
            #!/bin/sh
            printf '%s\\n' "$*" >> "\(pluginLog.path)"
            if [ "$1" = "plugin" ] && [ "$2" = "list" ]; then
              cat <<'EOF'
            PLUGIN STATUS
            ctrlx@ctrlx installed 1.0.0
            ctrlx-hooks@ctrlx installed 1.0.0
            EOF
              exit 0
            fi
            exit 0
            """.utf8).write(to: fakePluginCLI)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakePluginCLI.path)

            actor LiveCodexCore: AgentPluginMaintenance {
                let command: String
                let bundle: URL
                init(command: String, bundle: URL) {
                    self.command = command
                    self.bundle = bundle
                }

                func initialize(_: PluginEnv, host _: any PluginHost) { }
                func handleIngress(_: IngressFrame) -> PluginEvent? {
                    nil
                }

                func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
                func refreshProjects() { }
                func commandForLaunch(projectPath _: String) -> LaunchCommand? {
                    nil
                }

                func applySettings(_: Data) -> SettingsResult {
                    .applied
                }

                func shutdown() { }
                func bundledPluginVersion() -> String {
                    "1.1.0 + hooks 1.1.0"
                }

                func installStatus(configRoot: String?) async -> PluginInstallStatus {
                    await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).installStatus(configRoot: configRoot)
                }

                func install(configRoot: String?) async throws -> InstallResult {
                    try await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).install(configRoot: configRoot)
                }

                func reinstall(configRoot: String?) async throws -> PluginInstallStatus {
                    try await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).reinstall(configRoot: configRoot)
                }

                func uninstall(configRoot: String?) async throws {
                    try await CodexCLIInstaller(processRunner: .liveValue, command: command, marketplaceSource: bundle).uninstall(configRoot: configRoot)
                }
            }

            let codexTarget = AgentCLIManagedInstallation(
                agent: .codex,
                launcherPath: fakeCLI.path,
                binaryPath: fakeCLI.path,
                source: .nativeCodex(home: root.path)
            )
            let pluginLocation = AgentPluginLocation(pluginID: "codex", configRoot: configRoot.path)

            // Part A: Host stop sequence cancels queued local RPC before any write runs.
            let stopCoordinator = AgentMaintenanceCoordinator()
            let stopPluginCore = LiveCodexCore(command: fakePluginCLI.path, bundle: bundle)
            try await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[PreferencesService.self] = .inMemory()
                $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                $0[AgentPluginResourceClient.self] = .liveValue
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in
                        // swiftlint:disable:next custom_no_number_decimals - Keep all components of the version fixture.
                        agent == .codex ? .available(path: codexTarget.launcherPath, version: "0.161.0") : .missing
                    },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .codex ? codexTarget : nil },
                    maintain: { _, _, _ in
                        _ = try await AgentCLIProcess.run(executable: fakeCLI.path, arguments: [], timeout: 60, output: { _ in })
                    },
                    latestVersion: { agent, _ in agent == .codex ? "0.162.1" : "0.0.0" }
                )
            } operation: {
                let cliService = AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    coordinator: stopCoordinator,
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
                let pluginService = AgentPluginInstallations(
                    reminders: .inMemory(channel: .plugin),
                    coordinator: stopCoordinator
                ) { _ in stopPluginCore }

                cliService.start()
                await cliService.waitForOperation()
                await pluginService.refresh(pluginLocation)

                let codexUpdate = try #require(cliService.updates.first(where: { $0.agent == .codex }))
                cliService.startBannerUpdate(codexUpdate)
                for _ in 0..<200 where !FileManager.default.fileExists(atPath: cliEntered.path) {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(FileManager.default.fileExists(atPath: cliEntered.path))

                let rpcTask = Task {
                    await AgentPluginCLIService.handle(
                        .init(id: "queued-stop", method: method, params: ["plugin_id": .string("codex"), "config_root": .string(configRoot.path)]),
                        installations: pluginService
                    )
                }
                for _ in 0..<200 where pluginService.installations[pluginLocation]?.phase != "Waiting for CLI update…" {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(pluginService.installations[pluginLocation]?.phase == "Waiting for CLI update…")

                // Mirror exact AppCoordinator.shutdown() sequence.
                let started = ContinuousClock.now
                pluginService.beginStopping()
                cliService.beginStopping()
                await cliService.stop()
                await pluginService.stop()
                let elapsed = started.duration(to: .now)

                #expect(elapsed < .seconds(5))
                #expect(!cliService.isBusy)
                #expect(!pluginService.isBusy(pluginLocation))

                let response = await rpcTask.value
                #expect(response.result == nil)
                #expect(response.error != nil)

                // A late RPC arriving after stop() must also be rejected immediately.
                let late = await AgentPluginCLIService.handle(
                    .init(id: "late-stop", method: method, params: ["plugin_id": .string("codex"), "config_root": .string(configRoot.path)]),
                    installations: pluginService
                )
                #expect(late.result == nil)
                #expect(late.error?.code == "shutting_down")

                try await Task.sleep(for: .milliseconds(200))
                let calls = ((try? String(contentsOf: pluginLog, encoding: .utf8)) ?? "")
                    .split(separator: "\n")
                    .map(String.init)
                #expect(!calls.contains { $0.contains("plugin marketplace add") })
                #expect(!calls.contains { $0.contains("plugin add") })
                #expect(!calls.contains { $0.contains("plugin remove") })
            }

            // Part B (Control): when CLI update completes normally, the queued local RPC succeeds.
            actor CLIGate {
                var entered = false
                // swiftlint:disable:next custom_no_number_decimals - Keep all components of the version fixture.
                var version = "0.161.0"
                var release: CheckedContinuation<Void, Never>?

                func wait() async {
                    entered = true
                    await withCheckedContinuation { release = $0 }
                    version = "0.162.1"
                }

                func resume() {
                    release?.resume()
                    release = nil
                }
            }

            let normalCoordinator = AgentMaintenanceCoordinator()
            let cliGate = CLIGate()
            let normalPluginCore = ParallelCore(pluginID: "codex")
            await normalPluginCore.configure(root: configRoot.path, status: .installed(version: "1.0.0"), hold: false)
            try await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[PreferencesService.self] = .inMemory()
                $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in
                        let version = await cliGate.version
                        return agent == .codex ? .available(path: codexTarget.launcherPath, version: version) : .missing
                    },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in agent == .codex ? codexTarget : nil },
                    maintain: { _, _, _ in
                        await cliGate.wait()
                    },
                    latestVersion: { agent, _ in agent == .codex ? "0.162.1" : "0.0.0" }
                )
            } operation: {
                let cliService = AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    coordinator: normalCoordinator,
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in }
                )
                let pluginService = AgentPluginInstallations(
                    reminders: .inMemory(channel: .plugin),
                    coordinator: normalCoordinator
                ) { _ in normalPluginCore }

                cliService.start()
                await cliService.waitForOperation()
                await pluginService.refresh(pluginLocation)

                let codexUpdate = try #require(cliService.updates.first(where: { $0.agent == .codex }))
                cliService.startBannerUpdate(codexUpdate)
                for _ in 0..<200 where await !cliGate.entered {
                    try await Task.sleep(for: .milliseconds(10))
                }

                let rpcTask = Task {
                    await AgentPluginCLIService.handle(
                        .init(id: "queued-ok", method: method, params: ["plugin_id": .string("codex"), "config_root": .string(configRoot.path)]),
                        installations: pluginService
                    )
                }
                for _ in 0..<200 where pluginService.installations[pluginLocation]?.phase != "Waiting for CLI update…" {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(pluginService.installations[pluginLocation]?.phase == "Waiting for CLI update…")

                await cliGate.resume()
                let response = await rpcTask.value
                await cliService.waitForOperation()
                #expect(response.error == nil)
                #expect(response.result != nil)
            }
        }

        @Test("Antigravity's shared native-plugin row exposes working Check, Update and Uninstall controls")
        func antigravityControls() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let core = Core()
            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { _ in core }
            let location = AgentPluginLocation(pluginID: "antigravity", configRoot: "/fixture/gemini")
            await service.refresh(location)
            #expect(service.updates == [location])
            let host = NSHostingView(rootView: BundledAgentPluginRow(
                installations: service, location: location, folderPath: "~/.gemini",
                agentName: "Antigravity CLI", onRemove: nil
            ).padding())
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 220), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<100 {
                if await core.checks >= 2, service.installations[location]?.isBusy == false {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let check = try await button("Check", in: host)
            let checks = await core.checks
            #expect(press(check))
            for _ in 0..<100 {
                if await core.checks > checks, !service.installations[location, default: .init()].isBusy {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await core.checks > checks)
            #expect(try press(await button("Update", in: host)))
            for _ in 0..<100 {
                if service.installations[location]?.lastChange == .installed, service.installations[location]?.isBusy == false {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(service.installations[location]?.status == .installed(version: "1.1.0"))
            #expect(service.updates.isEmpty)
            #expect(await core.reinstalledRoots == ["/fixture/gemini"])
            #expect(try press(await button("Uninstall", in: host)))
            for _ in 0..<100 where service.installations[location]?.lastChange != .uninstalled {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(service.installations[location]?.status == .notInstalled)
            _ = try await button("Install", in: host)
        }

        @Test("Plugin update banner allows clicking Update directly and runs multiple plugins in parallel in the background")
        func pluginUpdateBannerDirectBackgroundUpdates() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let codexCore = ParallelCore(pluginID: "codex")
            let agyCore = ParallelCore(pluginID: "antigravity")
            let locCodex = AgentPluginLocation(pluginID: "codex", configRoot: "/fixture/codex")
            let locAgy = AgentPluginLocation(pluginID: "antigravity", configRoot: "/fixture/gemini")
            await codexCore.configure(root: "/fixture/codex", status: .installed(version: "1.0.0"), hold: true)
            await agyCore.configure(root: "/fixture/gemini", status: .installed(version: "1.0.0"), hold: true)

            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { id in
                id == "codex" ? codexCore : agyCore
            }
            await service.checkAtStartup([locAgy, locCodex])
            #expect(service.updates == [locAgy, locCodex])

            let host = NSHostingView(rootView: AgentPluginUpdateBannerContent(
                installations: service,
                displayName: { $0 == "codex" ? "Codex" : "Antigravity CLI" },
                openPluginSettings: { _ in }
            ))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 820, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            #expect(try press(await button("Update", in: host)))
            for _ in 0..<100 where service.updates != [locCodex] {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(service.updates == [locCodex])
            #expect(service.activeUpdates.map(\.location) == [locAgy])

            #expect(try press(await button("Update", in: host)))
            for _ in 0..<100 {
                if await codexCore.isActive(root: "/fixture/codex"), await agyCore.isActive(root: "/fixture/gemini") {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(service.updates.isEmpty)
            #expect(Set(service.activeUpdates.map(\.location)) == [locAgy, locCodex])

            await codexCore.releaseAll()
            await agyCore.releaseAll()
            await service.waitForOperations()
            #expect(service.activeUpdates.isEmpty)
            #expect(service.bannerOutcomes[locAgy] == .succeeded(installedVersion: "1.1.0"))
            #expect(service.bannerOutcomes[locCodex] == .succeeded(installedVersion: "1.1.0"))
        }

        @Test("Plugin update banner prioritizes idle updates over checking items and disables Update while refreshing")
        func pluginUpdateBannerDisablesUpdateWhileRefreshing() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let codexCore = Core()
            let agyCore = Core()
            let locCodex = AgentPluginLocation(pluginID: "codex", configRoot: "/fixture/codex")
            let locAgy = AgentPluginLocation(pluginID: "antigravity", configRoot: "/fixture/gemini")
            let service = AgentPluginInstallations(reminders: .inMemory(channel: .plugin)) { id in
                id == "codex" ? codexCore : agyCore
            }
            await service.checkAtStartup([locAgy, locCodex])
            #expect(service.updates == [locAgy, locCodex])

            // Pause a refresh on Antigravity (previously first): Codex (idle) must surface ahead of it.
            await agyCore.configure(.installed(version: "1.0.0"), blocked: true)
            let agyRefresh = Task { await service.refresh(locAgy) }
            for await _ in agyCore.checkStarted.stream {
                break
            }
            #expect(service.updates == [locCodex, locAgy])

            // Also pause Codex refresh so only refreshing items remain -> Update button must be disabled.
            await codexCore.configure(.installed(version: "1.0.0"), blocked: true)
            let codexRefresh = Task { await service.refresh(locCodex) }
            for await _ in codexCore.checkStarted.stream {
                break
            }

            let host = NSHostingView(rootView: AgentPluginUpdateBannerContent(
                installations: service,
                displayName: { $0 == "codex" ? "Codex" : "Antigravity CLI" },
                openPluginSettings: { _ in }
            ))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 820, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            let updateButton = try await button("Update", in: host)
            #expect(!isAccessibilityEnabled(updateButton))
            _ = press(updateButton)
            await agyCore.unblock()
            await codexCore.unblock()
            await agyRefresh.value
            await codexRefresh.value
            #expect(await agyCore.reinstalls == 0)
            #expect(await codexCore.reinstalls == 0)

            // Once idle again, pressing Update works normally.
            #expect(try press(await button("Update", in: host)))
            await service.waitForOperations()
            #expect(await agyCore.reinstalls == 1)
        }

        private func button(_ label: String, in view: NSView) async throws -> NSObject {
            for _ in 0..<100 {
                view.layoutSubtreeIfNeeded()
                var queue: [NSObject] = [view]
                while !queue.isEmpty {
                    let node = queue.removeFirst()
                    let name = NSSelectorFromString("accessibilityLabel")
                    if
                        node.responds(to: name), node.perform(name)?.takeUnretainedValue() as? String == label,
                        node.responds(to: NSSelectorFromString("accessibilityPerformPress")) {
                        return node
                    }
                    let children = NSSelectorFromString("accessibilityChildren")
                    if node.responds(to: children) {
                        queue += node.perform(children)?.takeUnretainedValue() as? [NSObject] ?? []
                    }
                    queue += (node as? NSView)?.subviews ?? []
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw AgentPluginInstallError("Missing button: \(label)")
        }

        private func isAccessibilityEnabled(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            guard let implementation = node.method(for: selector) else { return false }
            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        private func press(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard let implementation = node.method(for: selector) else { return false }
            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }
    }
#endif

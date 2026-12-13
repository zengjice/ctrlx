#if os(macOS)
    import AppKit
    import CtrlxCommon
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Foundation
    import SwiftUI
    import Testing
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

        private func press(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard let implementation = node.method(for: selector) else { return false }
            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }
    }
#endif

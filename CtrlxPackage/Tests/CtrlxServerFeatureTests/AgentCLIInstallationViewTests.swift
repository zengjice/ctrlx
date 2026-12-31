#if os(macOS)
    @testable import CtrlxCore
    import AppKit
    import CtrlxCommon
    import Dependencies
    import SwiftUI
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerFeature

    @Suite("Agent setup offscreen UI") @MainActor
    struct AgentCLIInstallationViewTests {
        final private class Measurement {
            var size: CGSize?
        }

        @Test("Setup fits its window with missing agents, managed installs, errors and active logs", arguments: [0, 1, 2, 3], [540, 620])
        func layout(scenario: Int, width: Int) async throws {
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(inspect: { agent, _ in
                    if scenario != 0 {
                        return agent == .codex ? .available(path: "/test/codex", version: "codex-cli 0.999.0") : .unavailable("Configured command is missing or not executable: /a/custom/location/with/a/long/path/claude. Check its path in Agents settings.")
                    }
                    return .missing
                }, install: { _, _ in Issue.record("Layout must never install") }, managedInstallation: { agent, _ in
                    guard scenario >= 2 else { return nil }
                    return .init(agent: agent, launcherPath: "/test/\(agent.command)", binaryPath: "/test/version/\(agent.command)", source: .homebrew(prefix: "/test", cask: agent == .codex ? "codex" : "claude-code@latest"))
                }, maintain: { _, _, event in
                    guard scenario == 3 else { Issue.record("Idle layout must never update or repair")
                        return
                    }
                    await event(.phase("Verifying official signatures"))
                    await event(.output("Checking agent signatures…\n"))
                    try await Task.sleep(for: .seconds(60))
                }, latestVersion: { _, _ in "0.0.0" })
            } operation: {
                AgentCLIInstallations(
                    reminders: .inMemory(channel: .cli),
                    command: { $0.command },
                    useInstalledCommand: { _, _, _ in Issue.record("Layout must never modify settings") }
                )
            }
            state.start()
            await state.waitForOperation()
            if scenario == 3 {
                state.maintain(.codex, action: .update)
            }
            defer { state.cancel() }
            _ = NSApplication.shared
            let measurement = Measurement()
            let view = NSHostingView(rootView: AgentCLIInstallationContent(installations: state, close: { }, launch: { _ in })
                .background(Color.white)
                .environment(\.colorScheme, .light)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { measurement.size = $0 })
            view.sizingOptions = []
            let height = width == 540 ? 420 : 460
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.close() }
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            view.layoutSubtreeIfNeeded()
            let size = try #require(measurement.size)
            #expect(size.width <= CGFloat(width))
            #expect(size.height <= CGFloat(height))
            if let folder = ProcessInfo.processInfo.environment["CTRLX_CLI_UI_SNAPSHOTS"] {
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let data = try #require(image.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("cli-setup-\(scenario)-\(width).png"))
            }
            await state.stop()
        }

        @Test("CLI update banner allows clicking Update directly and reveals the next CLI while running in background")
        func cliUpdateBannerDirectBackgroundUpdates() async throws {
            actor Gate {
                var active: Set<InstallableAgentCLI> = []
                var continuations: [InstallableAgentCLI: CheckedContinuation<Void, Never>] = [:]
                var versions: [InstallableAgentCLI: String] = [
                    .codex: "1.0.0",
                    .antigravity: "1.6.1",
                ]

                func inspect(_ agent: InstallableAgentCLI) -> AgentCLIAvailability {
                    guard let version = versions[agent] else { return .missing }
                    return .available(path: agent.nativePath(), version: version)
                }

                func latest(_ agent: InstallableAgentCLI) -> String {
                    agent == .codex ? "1.1.0" : agent == .antigravity ? "1.6.2" : "0.0.0"
                }

                func target(_ agent: InstallableAgentCLI) -> AgentCLIManagedInstallation? {
                    guard versions[agent] != nil else { return nil }
                    let source: AgentCLIManagedInstallation.Source = agent == .codex
                        ? .nativeCodex(home: "/native/codex")
                        : .nativeAntigravity(home: "/native/agy")
                    return .init(agent: agent, launcherPath: agent.nativePath(), binaryPath: "/native/bin/\(agent.command)", source: source)
                }

                func maintain(_ agent: InstallableAgentCLI) async {
                    active.insert(agent)
                    defer { active.remove(agent) }
                    await withCheckedContinuation { continuations[agent] = $0 }
                    versions[agent] = latest(agent)
                }

                func releaseAll() {
                    let pending = continuations
                    continuations.removeAll()
                    for continuation in pending.values {
                        continuation.resume()
                    }
                }
            }

            let gate = Gate()
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in await gate.inspect(agent) },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in await gate.target(agent) },
                    maintain: { _, target, _ in await gate.maintain(target.agent) },
                    latestVersion: { agent, _ in await gate.latest(agent) }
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
            #expect(state.updates.map(\.agent) == [.codex, .antigravity])

            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let host = NSHostingView(rootView: AgentCLIUpdateBannerContent(
                installations: state,
                openAgentSettings: { _ in },
                openSetupDetails: { }
            ))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 820, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            // Click Update for Codex directly in the banner -> Antigravity immediately appears next.
            let firstUpdate = try await button("Update", in: host)
            #expect(press(firstUpdate))
            for _ in 0..<100 where state.updates.first?.agent != .antigravity {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(state.updates.first?.agent == .antigravity)
            #expect(state.activeUpdates.map(\.agent) == [.codex])

            // Click Update for Antigravity while Codex is still running in the background.
            let secondUpdate = try await button("Update", in: host)
            #expect(press(secondUpdate))
            for _ in 0..<100 where await gate.active.count < 2 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(state.updates.isEmpty)
            #expect(Set(state.activeUpdates.map(\.agent)) == [.codex, .antigravity])

            await gate.releaseAll()
            await state.waitForOperation()
            #expect(state.activeUpdates.isEmpty)
            #expect(state.bannerOutcomes[.codex] == .succeeded(installedVersion: "1.1.0"))
            #expect(state.bannerOutcomes[.antigravity] == .succeeded(installedVersion: "1.6.2"))
            await state.stop()
        }

        @Test("CLI update banner prioritizes idle updates while another agent refreshes and disables Update while checking")
        func cliUpdateBannerDisablesUpdateWhileRefreshing() async throws {
            actor RefreshGate {
                var holdLatest: Set<InstallableAgentCLI> = []
                var continuations: [InstallableAgentCLI: CheckedContinuation<Void, Never>] = [:]
                var entered: Set<InstallableAgentCLI> = []
                var maintenanceCalls = 0
                var versions: [InstallableAgentCLI: String] = [
                    .codex: "1.0.0",
                    .antigravity: "1.6.1",
                ]

                func inspect(_ agent: InstallableAgentCLI) -> AgentCLIAvailability {
                    guard let version = versions[agent] else { return .missing }
                    return .available(path: agent.nativePath(), version: version)
                }

                func target(_ agent: InstallableAgentCLI) -> AgentCLIManagedInstallation? {
                    guard versions[agent] != nil else { return nil }
                    let source: AgentCLIManagedInstallation.Source = agent == .codex
                        ? .nativeCodex(home: "/native/codex")
                        : .nativeAntigravity(home: "/native/agy")
                    return .init(agent: agent, launcherPath: agent.nativePath(), binaryPath: "/native/bin/\(agent.command)", source: source)
                }

                func configureHold(_ agents: Set<InstallableAgentCLI>) {
                    holdLatest = agents
                    entered.removeAll()
                }

                func hasEntered(_ agent: InstallableAgentCLI) -> Bool {
                    entered.contains(agent)
                }

                func release(_ agent: InstallableAgentCLI) {
                    holdLatest.remove(agent)
                    continuations.removeValue(forKey: agent)?.resume()
                }

                func latest(_ agent: InstallableAgentCLI) async -> String {
                    if holdLatest.contains(agent) {
                        entered.insert(agent)
                        await withCheckedContinuation { continuation in
                            if !holdLatest.contains(agent) {
                                continuation.resume()
                                return
                            }
                            continuations[agent] = continuation
                        }
                    }
                    return agent == .codex ? "1.1.0" : agent == .antigravity ? "1.6.2" : "0.0.0"
                }

                func maintain(_ agent: InstallableAgentCLI) {
                    maintenanceCalls += 1
                    versions[agent] = agent == .codex ? "1.1.0" : "1.6.2"
                }
            }

            let gate = RefreshGate()
            let state = withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[AgentCLIClient.self] = .init(
                    inspect: { agent, _ in await gate.inspect(agent) },
                    install: { _, _ in },
                    managedInstallation: { agent, _ in await gate.target(agent) },
                    maintain: { _, target, _ in await gate.maintain(target.agent) },
                    latestVersion: { agent, _ in await gate.latest(agent) }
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
            #expect(state.updates.map(\.agent) == [.codex, .antigravity])

            // Pause Codex refresh -> idle Antigravity surfaces first!
            await gate.configureHold([.codex, .antigravity])
            state.refresh(.codex)
            for _ in 0..<100 where await !gate.hasEntered(.codex) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(state.updates.map(\.agent) == [.antigravity, .codex])

            // Pause Antigravity refresh too -> Update button must be disabled while checking.
            state.refresh(.antigravity)
            for _ in 0..<100 where await !gate.hasEntered(.antigravity) {
                try await Task.sleep(for: .milliseconds(10))
            }

            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let host = NSHostingView(rootView: AgentCLIUpdateBannerContent(
                installations: state,
                openAgentSettings: { _ in },
                openSetupDetails: { }
            ))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 820, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            let updateButton = try await button("Update", in: host)
            #expect(!isAccessibilityEnabled(updateButton))
            _ = press(updateButton)

            await gate.release(.codex)
            await gate.release(.antigravity)
            await state.waitForOperation()
            #expect(await gate.maintenanceCalls == 0)

            // Once idle, pressing Update starts the upgrade normally.
            #expect(try press(await button("Update", in: host)))
            await state.waitForOperation()
            #expect(await gate.maintenanceCalls == 1)
            await state.stop()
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
            throw AgentCLIError(message: "Missing button: \(label)")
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

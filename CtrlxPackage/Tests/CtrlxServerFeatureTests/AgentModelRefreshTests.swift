@testable import CtrlxCore
import AppKit
import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct AgentModelRefreshTests {
    @Test("Passing through a tab cancels discovery and a hidden strip starts no read")
    func briefVisit() async throws {
        try await withFixture { coordinator, host, reads, render in
            render("%1", true)
            try await Task.sleep(for: .milliseconds(100))
            render("%2", false)
            try await Task.sleep(for: .milliseconds(400))
            #expect(reads.value == 0)
            render("%2", true)
            try await waitForRead(reads)
            #expect(reads.value == 1)
            host.rootView = AnyView(EmptyView())
            #expect(try coordinator.agentModelDisplayCache.entry(for: cacheKey(coordinator, paneID: "%1")) == nil)
        }
    }

    @Test("Returning to cached buttons does not read before the existing freshness deadline")
    func recentVisit() async throws {
        try await withFixture { coordinator, _, reads, render in
            let snapshot = AgentModelSnapshot(runtimeID: "fixture", models: [.init(id: "model", name: "Model", efforts: ["high"], defaultEffort: "high")], selection: .init(model: "model", effort: "high"), unavailableReason: nil)
            try coordinator.agentModelDisplayCache.store(snapshot, for: cacheKey(coordinator, paneID: "%1"), now: .now.advanced(by: .seconds(-1)))
            render("%1", true)
            try await Task.sleep(for: .milliseconds(400))
            #expect(reads.value == 0)
            render("%2", false)
            render("%1", true)
            try await Task.sleep(for: .milliseconds(400))
            #expect(reads.value == 0)
            try await waitForRead(reads)
            #expect(reads.value == 1)
        }
    }

    @Test("Cached rejection does not swallow clicks; switching shows progress and prevents duplicates", arguments: ["model-second", "effort-low"])
    func staleRejection(control: String) async throws {
        let hold = LockIsolated(true)
        defer { hold.setValue(false) }
        try await withFixture(hold: hold) { coordinator, host, reads, render in
            try coordinator.agentModelDisplayCache.store(buttonSnapshot(reason: "Clear the terminal draft first."), for: cacheKey(coordinator, paneID: "%1"))
            render("%1", true)
            let button = try await element(in: host, identifier: "model-shortcut-\(control)")
            #expect(action("isAccessibilityEnabled", on: button))
            let current = try await element(in: host, identifier: "model-shortcut-model-current")
            #expect(!action("isAccessibilityEnabled", on: current))
            #expect(action("accessibilityPerformPress", on: button))
            _ = try await element(in: host, identifier: "model-shortcuts-switching")
            try await waitForRead(reads)
            #expect(!action("isAccessibilityEnabled", on: button))
            _ = action("accessibilityPerformPress", on: button)
            try await Task.sleep(for: .milliseconds(100))
            #expect(reads.value == 1)

            hold.setValue(false)
            try await dismissFailure(in: host)
            let retry = try await element(in: host, identifier: "model-shortcut-\(control)")
            #expect(action("isAccessibilityEnabled", on: retry))
            #expect(action("accessibilityPerformPress", on: retry))
            try await dismissFailure(in: host)
            #expect(reads.value == 2)
        }
    }

    @Test("A failed poll stays nonmodal and does not block a fresh switch request")
    func retryAfterReadFailure() async throws {
        try await withFixture { coordinator, host, reads, render in
            try coordinator.agentModelDisplayCache.store(buttonSnapshot(), for: cacheKey(coordinator, paneID: "%1"), now: .now.advanced(by: .seconds(-4)))
            render("%1", true)
            _ = try await element(in: host, identifier: "model-shortcuts-warning")
            #expect(reads.value == 1)
            #expect(host.window?.sheets.isEmpty == true)
            let button = try await element(in: host, identifier: "model-shortcut-model-second")
            #expect(action("isAccessibilityEnabled", on: button))
            #expect(action("accessibilityPerformPress", on: button))
            try await dismissFailure(in: host)
            #expect(reads.value == 2)
        }
    }

    @Test("A late switch failure does not open an alert in a different tab")
    func leaveDuringSwitch() async throws {
        let hold = LockIsolated(true)
        defer { hold.setValue(false) }
        try await withFixture(hold: hold) { coordinator, host, reads, render in
            for paneID in ["%1", "%2"] {
                try coordinator.agentModelDisplayCache.store(buttonSnapshot(), for: cacheKey(coordinator, paneID: paneID))
            }
            render("%1", true)
            let button = try await element(in: host, identifier: "model-shortcut-model-second")
            #expect(action("accessibilityPerformPress", on: button))
            try await waitForRead(reads)
            render("%2", true)
            _ = try await element(in: host, identifier: "model-shortcut-effort-low")
            hold.setValue(false)
            for _ in 0..<50 where coordinator.agentModelRequests.contains("%1") {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!coordinator.agentModelRequests.contains("%1"))
            try await Task.sleep(for: .milliseconds(100))
            #expect(host.window?.sheets.isEmpty == true)
            let otherButton = try await element(in: host, identifier: "model-shortcut-model-second")
            #expect(action("isAccessibilityEnabled", on: otherButton))
        }
    }

    @Test("R09: Startup nil -> UUID transition keeps buttons visible, disables clicks until confirmed, and does not show alerts")
    func startupTransitionDisablesInlineButtonsUntilConfirmed() async throws {
        let hold = LockIsolated(true)
        defer { hold.setValue(false) }
        try await withFixture(hold: hold) { coordinator, host, reads, render in
            let identity = try #require(coordinator.windowManager.paneStates["%1"]?.workspaceIdentity)
            let unboundKey = AgentModelDisplayCache.Key(
                hostID: "local",
                pane: identity,
                pluginID: "codex",
                runtimeID: "rt-1",
                conversationID: nil
            )
            let unboundSnapshot = AgentModelSnapshot(
                runtimeID: "rt-1",
                models: [
                    .init(id: "current", name: "Current Model", efforts: ["low", "high"], defaultEffort: "high"),
                    .init(id: "second", name: "Second Model", efforts: ["low", "high"], defaultEffort: "high"),
                ],
                selection: .init(model: "current", effort: "high"),
                unavailableReason: nil,
                conversationID: nil
            )
            coordinator.agentModelDisplayCache.store(unboundSnapshot, for: unboundKey)
            // Transition pane %1 from nil -> bound conversation on the same runtimeID.
            coordinator.windowManager.setPaneStatesForPreview([
                PaneState(
                    paneId: "%1",
                    agentSession: .init(paneId: "%1", pluginID: "codex", processRuntimeID: "rt-1"),
                    claudeSessionID: "bound-conv-1",
                    workspaceIdentity: identity
                ),
            ])
            render("%1", true)
            // Preview button renders immediately AND is disabled while awaiting startup confirmation.
            let previewButton = try await element(in: host, identifier: "model-shortcut-model-second")
            #expect(!action("isAccessibilityEnabled", on: previewButton))
            // Immediate live read starts without 300ms delay.
            try await waitForRead(reads)
            #expect(reads.value == 1)
            #expect(host.window?.sheets.isEmpty == true)
            hold.setValue(false)
        }
    }

    @Test("R09: Live read returning nil conversationID keeps startup preview disabled until matching conversationID arrives")
    func startupConfirmationWaitsForMatchingConversationID() async throws {
        let readCount = LockIsolated(0)
        let switchRequests = LockIsolated<[String?]>([])
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let coordinator = AppCoordinator()
            coordinator.pluginRegistry = PluginRegistry()
            let identity = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let unboundKey = AgentModelDisplayCache.Key(
                hostID: "local",
                pane: identity,
                pluginID: "codex",
                runtimeID: "rt-1",
                conversationID: nil
            )
            let boundKey = AgentModelDisplayCache.Key(
                hostID: "local",
                pane: identity,
                pluginID: "codex",
                runtimeID: "rt-1",
                conversationID: "bound-conv-1"
            )
            let models: [AgentModelOption] = [
                .init(id: "current", name: "Current Model", efforts: ["low", "high"], defaultEffort: "high"),
                .init(id: "second", name: "Second Model", efforts: ["low", "high"], defaultEffort: "high"),
            ]
            coordinator.agentModelDisplayCache.store(
                AgentModelSnapshot(runtimeID: "rt-1", models: models, selection: .init(model: "current", effort: "high"), unavailableReason: nil, conversationID: nil),
                for: unboundKey
            )
            coordinator.windowManager.setPaneStatesForPreview([
                PaneState(
                    paneId: "%1",
                    agentSession: .init(paneId: "%1", pluginID: "codex", processRuntimeID: "rt-1"),
                    claudeSessionID: "bound-conv-1",
                    workspaceIdentity: identity
                ),
            ])

            let host = NSHostingView(rootView: AnyView(EmptyView()))
            let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 800, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            NSApplication.shared.setActivationPolicy(.accessory)
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate()
            defer {
                host.rootView = AnyView(EmptyView())
                window.close()
            }

            host.rootView = AnyView(
                AgentModelStatusBar(
                    hostID: nil,
                    paneID: "%1",
                    isVisible: true,
                    modelRequest: { controls in
                        if controls.selection != nil {
                            switchRequests.withValue { $0.append(controls.expectedConversationID) }
                            return AgentModelSnapshot(runtimeID: "rt-1", models: models, selection: controls.selection, unavailableReason: nil, conversationID: "bound-conv-1")
                        }
                        let attempt = readCount.withValue { $0 += 1; return $0 }
                        // First read returns matching runtimeID + models, but conversationID == nil.
                        // Second read returns matching conversationID == "bound-conv-1".
                        return AgentModelSnapshot(
                            runtimeID: "rt-1",
                            models: models,
                            selection: .init(model: "current", effort: "high"),
                            unavailableReason: nil,
                            conversationID: attempt == 1 ? nil : "bound-conv-1"
                        )
                    }
                )
                .id("%1")
                .environment(coordinator)
                .environment(coordinator.windowManager)
                .environment(coordinator.settings)
            )
            host.layoutSubtreeIfNeeded()

            // Wait for read #1 (nil conversationID) to finish.
            for _ in 0..<80 where readCount.value < 1 {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(60))
            #expect(readCount.value == 1)

            // Button MUST stay disabled and display cache must NOT record unverified boundKey!
            let stillDisabled = try await element(in: host, identifier: "model-shortcut-model-second")
            #expect(!action("isAccessibilityEnabled", on: stillDisabled))
            #expect(coordinator.agentModelDisplayCache.entry(for: boundKey) == nil)
            #expect(window.sheets.isEmpty)

            // Wait for read #2 (matching conversationID == "bound-conv-1") via the 3s poll loop.
            for _ in 0..<200 where readCount.value < 2 {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(readCount.value >= 2)
            for _ in 0..<50 {
                let btn = try await element(in: host, identifier: "model-shortcut-model-second")
                if action("isAccessibilityEnabled", on: btn) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let enabledButton = try await element(in: host, identifier: "model-shortcut-model-second")
            #expect(action("isAccessibilityEnabled", on: enabledButton))
            #expect(coordinator.agentModelDisplayCache.entry(for: boundKey)?.snapshot.conversationID == "bound-conv-1")

            // Clicking now sends the switch with verified conversationID and produces zero alerts.
            #expect(action("accessibilityPerformPress", on: enabledButton))
            for _ in 0..<50 where switchRequests.value.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(switchRequests.value == ["bound-conv-1"])
            #expect(window.sheets.isEmpty)
        }
    }

    @Test("R09: Mismatched non-nil session B followed by read failure keeps controls disabled until target session A is confirmed")
    func mismatchedSessionThenErrorKeepsControlsDisabledUntilTargetArrives() async throws {
        let readCount = LockIsolated(0)
        let switchRequests = LockIsolated<[String?]>([])
        let models: [AgentModelOption] = [
            .init(id: "current", name: "Current Model", efforts: ["low", "high"], defaultEffort: "high"),
            .init(id: "second", name: "Second Model", efforts: ["low", "high"], defaultEffort: "high"),
        ]
        struct SimulatedReadError: LocalizedError {
            var errorDescription: String? { "Temporary model read failure" }
        }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let coordinator = AppCoordinator()
            coordinator.pluginRegistry = PluginRegistry()
            let identity = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let unboundKey = AgentModelDisplayCache.Key(hostID: "local", pane: identity, pluginID: "codex", runtimeID: "rt-1", conversationID: nil)
            let targetKey = AgentModelDisplayCache.Key(hostID: "local", pane: identity, pluginID: "codex", runtimeID: "rt-1", conversationID: "conv-A")
            coordinator.agentModelDisplayCache.store(
                AgentModelSnapshot(runtimeID: "rt-1", models: models, selection: .init(model: "current", effort: "high"), unavailableReason: nil, conversationID: nil),
                for: unboundKey
            )
            coordinator.windowManager.setPaneStatesForPreview([
                PaneState(
                    paneId: "%1",
                    agentSession: .init(paneId: "%1", pluginID: "codex", processRuntimeID: "rt-1"),
                    claudeSessionID: "conv-A",
                    workspaceIdentity: identity
                ),
            ])

            let host = NSHostingView(rootView: AnyView(EmptyView()))
            let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 800, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            NSApplication.shared.setActivationPolicy(.accessory)
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate()
            defer {
                host.rootView = AnyView(EmptyView())
                window.close()
            }

            let renderBar: @MainActor (Bool) -> Void = { visible in
                host.rootView = AnyView(
                    AgentModelStatusBar(
                        hostID: nil,
                        paneID: "%1",
                        isVisible: visible,
                        modelRequest: { controls in
                            if controls.selection != nil {
                                switchRequests.withValue { $0.append(controls.expectedConversationID) }
                                return AgentModelSnapshot(runtimeID: "rt-1", models: models, selection: controls.selection, unavailableReason: nil, conversationID: "conv-A")
                            }
                            let attempt = readCount.withValue { $0 += 1; return $0 }
                            switch attempt {
                            case 1:
                                // Non-nil wrong conversation B!
                                return AgentModelSnapshot(runtimeID: "rt-1", models: models, selection: .init(model: "current", effort: "high"), unavailableReason: nil, conversationID: "conv-B")
                            case 2:
                                // Next poll fails!
                                throw SimulatedReadError()
                            default:
                                // Final read confirms target conversation A!
                                return AgentModelSnapshot(runtimeID: "rt-1", models: models, selection: .init(model: "current", effort: "high"), unavailableReason: nil, conversationID: "conv-A")
                            }
                        }
                    )
                    .id("%1")
                    .environment(coordinator)
                    .environment(coordinator.windowManager)
                    .environment(coordinator.settings)
                )
                host.layoutSubtreeIfNeeded()
            }

            renderBar(true)

            // 1. After read #1 returns wrong session B: button MUST remain disabled, uncached, zero switch requests.
            for _ in 0..<80 where readCount.value < 1 { try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: .milliseconds(60))
            #expect(readCount.value == 1)
            let afterB = try await element(in: host, identifier: "model-shortcut-model-second")
            #expect(!action("isAccessibilityEnabled", on: afterB))
            #expect(coordinator.agentModelDisplayCache.entry(for: targetKey) == nil)
            #expect(switchRequests.value.isEmpty)

            // 2. After read #2 throws an error: wrong session B must NOT re-enable buttons!
            // Unconfirmed snapshot is cleared so error text shows and zero enabled model buttons exist.
            for _ in 0..<200 where readCount.value < 2 { try await Task.sleep(for: .milliseconds(25)) }
            try await Task.sleep(for: .milliseconds(80))
            #expect(readCount.value == 2)
            #expect(coordinator.agentModelDisplayCache.entry(for: targetKey) == nil)
            #expect(switchRequests.value.isEmpty)
            // Verify the error text is shown instead of an enabled button pointing at session B.
            _ = try await element(in: host, label: "Temporary model read failure")

            // 3. Revisit tab so read #3 runs promptly and returns matching session A -> button enables and targets A.
            renderBar(false)
            try await Task.sleep(for: .milliseconds(30))
            renderBar(true)
            for _ in 0..<100 where readCount.value < 3 { try await Task.sleep(for: .milliseconds(25)) }
            let afterA = try await element(in: host, identifier: "model-shortcut-model-second")
            for _ in 0..<50 where !action("isAccessibilityEnabled", on: afterA) {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(action("isAccessibilityEnabled", on: afterA))
            #expect(coordinator.agentModelDisplayCache.entry(for: targetKey)?.snapshot.conversationID == "conv-A")
            #expect(action("accessibilityPerformPress", on: afterA))
            for _ in 0..<50 where switchRequests.value.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            #expect(switchRequests.value == ["conv-A"])
            #expect(window.sheets.isEmpty)
        }
    }

    @Test("R07: Startup nil -> UUID during in-flight cold discovery cancels first read, launches bound discovery, and enables controls")
    func inFlightStartupNilToUUIDTransitionMetrics() async throws {
        let discoveryStarts = LockIsolated(0)
        let discoveryCancellations = LockIsolated(0)
        let holdFirst = LockIsolated(true)
        let models: [AgentModelOption] = [
            .init(id: "current", name: "Current Model", efforts: ["low", "high"], defaultEffort: "high"),
            .init(id: "second", name: "Second Model", efforts: ["low", "high"], defaultEffort: "high"),
        ]

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let coordinator = AppCoordinator()
            coordinator.pluginRegistry = PluginRegistry()
            let identity = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            coordinator.windowManager.setPaneStatesForPreview([
                PaneState(
                    paneId: "%1",
                    agentSession: .init(paneId: "%1", pluginID: "codex", processRuntimeID: "rt-1"),
                    claudeSessionID: nil,
                    workspaceIdentity: identity
                ),
            ])

            let host = NSHostingView(rootView: AnyView(EmptyView()))
            let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 800, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            NSApplication.shared.setActivationPolicy(.accessory)
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate()
            defer {
                host.rootView = AnyView(EmptyView())
                window.close()
            }

            let t0 = ContinuousClock.now
            host.rootView = AnyView(
                AgentModelStatusBar(
                    hostID: nil,
                    paneID: "%1",
                    isVisible: true,
                    modelRequest: { _ in
                        let attempt = discoveryStarts.withValue { $0 += 1; return $0 }
                        if attempt == 1 {
                            do {
                                while holdFirst.value {
                                    try await Task.sleep(for: .milliseconds(20))
                                }
                            } catch is CancellationError {
                                discoveryCancellations.withValue { $0 += 1 }
                                throw CancellationError()
                            }
                            return AgentModelSnapshot(runtimeID: "rt-1", models: models, selection: .init(model: "current", effort: "high"), unavailableReason: nil, conversationID: nil)
                        }
                        try await Task.sleep(for: .milliseconds(20))
                        return AgentModelSnapshot(runtimeID: "rt-1", models: models, selection: .init(model: "current", effort: "high"), unavailableReason: nil, conversationID: "bound-conv-1")
                    }
                )
                .id("%1")
                .environment(coordinator)
                .environment(coordinator.windowManager)
                .environment(coordinator.settings)
            )
            host.layoutSubtreeIfNeeded()

            // Wait for cold unbound discovery #1 to start (after 300ms briefVisit debounce).
            for _ in 0..<80 where discoveryStarts.value < 1 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(discoveryStarts.value == 1)

            // Transition nil -> UUID while discovery #1 is still in-flight!
            coordinator.windowManager.setPaneStatesForPreview([
                PaneState(
                    paneId: "%1",
                    agentSession: .init(paneId: "%1", pluginID: "codex", processRuntimeID: "rt-1"),
                    claudeSessionID: "bound-conv-1",
                    workspaceIdentity: identity
                ),
            ])

            // Wait for discovery #1 cancellation and discovery #2 completion.
            let button = try await element(in: host, identifier: "model-shortcut-model-second")
            for _ in 0..<80 where !action("isAccessibilityEnabled", on: button) {
                try await Task.sleep(for: .milliseconds(20))
            }
            let elapsed = ContinuousClock.now - t0
            let elapsedMs = Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
            #expect(discoveryCancellations.value == 1)
            #expect(discoveryStarts.value == 2)
            #expect(action("isAccessibilityEnabled", on: button))
            #expect(window.sheets.isEmpty)
            // First 300ms debounce + cancellation + second 300ms debounce + 20ms mock discovery (~620–900ms total).
            #expect(elapsedMs >= 550 && elapsedMs < 3_000)
        }
    }

    private func buttonSnapshot(reason: String? = nil) -> AgentModelSnapshot {
        .init(runtimeID: "fixture", models: [
            .init(id: "current", name: "Current Model", efforts: ["low", "high"], defaultEffort: "high"),
            .init(id: "second", name: "Second Model", efforts: ["low", "high"], defaultEffort: "high"),
        ], selection: .init(model: "current", effort: "high"), unavailableReason: reason, conversationID: "fixture-conv")
    }

    private func dismissFailure(in host: NSView) async throws {
        let window = try #require(host.window)
        for _ in 0..<50 where window.sheets.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        let sheet = try #require(window.sheets.first)
        _ = try await element(in: sheet, label: "No supported Agent is running in the selected pane.")
        let okay = try await element(in: sheet, label: "OK")
        let button = try #require((okay as? NSButtonCell)?.controlView as? NSButton)
        button.performClick(nil)
        for _ in 0..<50 where !window.sheets.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(window.sheets.isEmpty)
    }

    private func element(in root: NSObject, identifier: String? = nil, label: String? = nil) async throws -> NSObject {
        for _ in 0..<50 {
            var queue: [Any] = [root]
            while !queue.isEmpty {
                guard let next = queue.removeFirst() as? NSObject else { continue }
                if let identifier, attribute("accessibilityIdentifier", from: next) as? String == identifier {
                    return next
                }
                if let label, ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].contains(where: { attribute($0, from: next) as? String == label }) {
                    return next
                }
                queue += attribute("accessibilityChildren", from: next) as? [Any] ?? []
                if let view = next as? NSView {
                    queue += view.subviews
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw ModelControlTestError.missingControl(identifier ?? label ?? "unknown")
    }

    private func attribute(_ name: String, from node: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue()
    }

    /// SwiftUI accessibility nodes do not declare the full NSAccessibility protocol.
    private func action(_ name: String, on node: NSObject) -> Bool {
        let selector = NSSelectorFromString(name)
        guard node.responds(to: selector), let implementation = node.method(for: selector) else { return false }
        let call = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
        return call(node, selector)
    }

    private func cacheKey(_ coordinator: AppCoordinator, paneID: String) throws -> AgentModelDisplayCache.Key {
        let identity = try #require(coordinator.windowManager.paneStates[paneID]?.workspaceIdentity)
        return .init(hostID: "local", pane: identity, pluginID: "codex", conversationID: "fixture-conv")
    }

    private func waitForRead(_ reads: LockIsolated<Int>) async throws {
        for _ in 0..<150 {
            if reads.value > 0 {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Visible model strip never started its read")
    }

    private func withFixture(hold: LockIsolated<Bool> = LockIsolated(false), _ operation: @MainActor (AppCoordinator, NSHostingView<AnyView>, LockIsolated<Int>, @MainActor (String, Bool) -> Void) async throws -> Void) async throws {
        let reads = LockIsolated(0)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                #expect(arguments.contains("list-panes"))
                #expect(executable != "/bin/ps")
                reads.withValue { $0 += 1 }
                while hold.value {
                    try await Task.sleep(for: .milliseconds(20))
                }
                // No Agent found: this read must fail without starting a real CLI.
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            _ = NSApplication.shared
            NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let coordinator = AppCoordinator()
            coordinator.pluginRegistry = PluginRegistry()
            coordinator.windowManager.setPaneStatesForPreview(["%1", "%2"].map { paneID in
                PaneState(paneId: paneID, agentSession: .init(paneId: paneID, pluginID: "codex"), claudeSessionID: "fixture-conv", workspaceIdentity: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()))
            })
            let host = NSHostingView(rootView: AnyView(EmptyView()))
            let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 800, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            NSApplication.shared.setActivationPolicy(.accessory)
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate()
            defer {
                host.rootView = AnyView(EmptyView())
                window.close()
            }
            let render: @MainActor (String, Bool) -> Void = { paneID, visible in
                host.rootView = AnyView(AgentModelStatusBar(hostID: nil, paneID: paneID, isVisible: visible)
                    .id(paneID)
                    .environment(coordinator)
                    .environment(coordinator.windowManager)
                    .environment(coordinator.settings))
                host.layoutSubtreeIfNeeded()
            }
            try await operation(coordinator, host, reads, render)
        }
    }
}

private enum ModelControlTestError: Error {
    case missingControl(String)
}

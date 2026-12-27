#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxCommon

    @MainActor
    @Suite(.serialized)
    struct AgentWorkflowDirectoryGuardUITests {
        private func attribute(_ name: String, from node: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            guard node.responds(to: selector) else { return nil }
            return node.perform(selector)?.takeUnretainedValue()
        }

        private func element(_ id: String, in root: Any, attributeName: String = "accessibilityIdentifier") -> NSObject? {
            guard let object = root as? NSObject else { return nil }
            if attribute(attributeName, from: object) as? String == id {
                return object
            }
            for child in attribute("accessibilityChildren", from: object) as? [Any] ?? [] {
                if let found = element(id, in: child, attributeName: attributeName) {
                    return found
                }
            }
            if let view = object as? NSView {
                for child in view.subviews {
                    if let found = element(id, in: child, attributeName: attributeName) {
                        return found
                    }
                }
            }
            if let window = object as? NSWindow {
                for sheet in window.sheets {
                    if let found = element(id, in: sheet, attributeName: attributeName) {
                        return found
                    }
                }
            }
            return nil
        }

        private func press(_ object: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard object.responds(to: selector), let method = object.method(for: selector) else { return false }
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }

        private func isEnabled(_ object: NSObject) -> Bool {
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            guard object.responds(to: selector), let method = object.method(for: selector) else { return false }
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }

        private func containsText(_ needle: String, in root: Any) -> Bool {
            guard let object = root as? NSObject else { return false }
            for attr in ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"] {
                if let value = attribute(attr, from: object) as? String, value.localizedCaseInsensitiveContains(needle) {
                    return true
                }
            }
            for child in attribute("accessibilityChildren", from: object) as? [Any] ?? [] where containsText(needle, in: child) {
                return true
            }
            if let view = object as? NSView {
                for child in view.subviews where containsText(needle, in: child) {
                    return true
                }
            }
            return false
        }

        private func enableAccessibility() {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        }

        private func wait(_ message: String, _ condition: () -> Bool) async throws {
            for _ in 0..<150 {
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(condition(), "\(message)")
        }

        private func makeInstance(hostID: UUID, name: String, paneID: String, directory: String) -> AgentWorkflowInstance {
            AgentWorkflowInstance(
                id: UUID(),
                hostID: hostID,
                pluginID: "codex",
                processID: 1_000,
                processRuntimeID: "rt-\(paneID)",
                workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: paneID,
                conversationID: "conv-\(paneID)",
                displayName: name,
                workingDirectory: directory,
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
        }

        private func makeTwoRoleDefinition(
            hostID: UUID,
            scenarioID: String? = "feature",
            workingDirectory: String? = nil
        ) -> (AgentWorkflowDefinition, UUID, UUID) {
            let devRole = UUID()
            let revRole = UUID()
            let devNode = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole, input: .init(text: "Build"))
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole, input: .init(text: "Review"))
            var def = AgentWorkflowDefinition(
                name: "Directory Test",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id,
                participants: [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")],
                workingDirectory: workingDirectory
            )
            def.usesRoles = true
            if let scenarioID {
                def.template = .init(scenarioID: scenarioID, version: 1)
            }
            return (def, devRole, revRole)
        }

        @Test
        func editorWarnsOnCrossDirectoryWithoutBlockingSaveAndClearsTargetDirectoryExplicitly() async throws {
            enableAccessibility()
            let hostID = UUID()
            let dev = makeInstance(hostID: hostID, name: "Dev", paneID: "%1", directory: "/Users/alice/ctrlx")
            let rev = makeInstance(hostID: hostID, name: "Rev", paneID: "%2", directory: "/Users/alice/ctrlx/.worktrees/perf")
            var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "performance", workingDirectory: "/Users/alice/ctrlx")
            def.bind(dev.target, to: devRole)
            def.bind(rev.target, to: revRole)

            var savedPayloads: [(AgentWorkflowDefinition, Bool?)] = []
            let endpoint = AgentWorkflowEndpoint(
                id: "local",
                name: "This Mac",
                connected: { true },
                supported: { true },
                supportsDirectoryGuard: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog:
                    response.instances = .init(items: [dev, rev], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case let .save(definition, _, clearWorkingDirectory):
                    savedPayloads.append((definition, clearWorkingDirectory))
                    response.definition = definition
                default:
                    break
                }
                return response
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 1_200), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowEditor(
                endpoint: endpoint,
                definition: def,
                isNew: false,
                createAgent: nil,
                initialInstances: [dev, rev]
            ))
            window.orderBack(nil)
            defer { window.close() }

            // Collapsed Roles header immediately shows directory warning; Save stays enabled!
            try await wait("Collapsed Roles directory warning appears") {
                containsText("Role directories differ from the workflow target directory.", in: window)
            }
            // Expanding Roles shows the detailed directory warning banner too, including per-role paths.
            _ = try press(#require(element("workflow-agents-toggle", in: window)))
            try await wait("Expanded Roles directory warning banner appears") {
                element("workflow-directory-warning", in: window) != nil
            }
            let editorWarning = try #require(element("workflow-directory-warning", in: window))
            #expect(containsText("Target: /Users/alice/ctrlx", in: editorWarning))
            #expect(containsText("Developer: /Users/alice/ctrlx", in: editorWarning))
            #expect(containsText("Reviewer: /Users/alice/ctrlx/.worktrees/perf", in: editorWarning))
            let saveButton = try #require(element("workflow-editor-save", in: window))
            #expect(isEnabled(saveButton))

            // Expand More options and clear the existing target directory -> Save sends `clearWorkingDirectory == true`.
            _ = try press(#require(element("workflow-options-toggle", in: window)))
            try await wait("Clear target directory button appears") {
                element("workflow-target-directory-clear", in: window) != nil
            }
            _ = try press(#require(element("workflow-target-directory-clear", in: window)))
            try await Task.sleep(for: .milliseconds(50))
            _ = press(saveButton)
            try await wait("Save request captured") { !savedPayloads.isEmpty }
            let saved = try #require(savedPayloads.first)
            #expect(saved.0.workingDirectory == nil)
            #expect(saved.1 == true)

            // Template switching on a new workflow preserves `workingDirectory`.
            let newBlank = AgentWorkflowDefinition(
                name: "Template Preserve",
                hostID: hostID,
                nodes: [],
                edges: [],
                entryNodeID: UUID(),
                workingDirectory: "/Users/alice/ctrlx"
            )
            let newWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 1_200), styleMask: .titled, backing: .buffered, defer: false)
            newWindow.isReleasedWhenClosed = false
            newWindow.contentView = NSHostingView(rootView: AgentWorkflowEditor(
                endpoint: endpoint,
                definition: newBlank,
                isNew: true,
                createAgent: nil,
                initialInstances: [dev, rev]
            ))
            newWindow.orderBack(nil)
            defer { newWindow.close() }

            try await wait("Browse templates button appears") { element("workflow-scenarios", in: newWindow) != nil }
            _ = try press(#require(element("workflow-scenarios", in: newWindow)))
            try await wait("Template sheet opens") { !newWindow.sheets.isEmpty }
            let sheet = try #require(newWindow.sheets.first)
            try await wait("Bugfix scenario appears") { element("workflow-scenario-bugfix", in: sheet) != nil }
            _ = try press(#require(element("workflow-scenario-bugfix", in: sheet)))
            try await wait("Apply scenario button appears") { element("workflow-apply-scenario", in: sheet) != nil }
            _ = try press(#require(element("workflow-apply-scenario", in: sheet)))
            try await wait("Template sheet closes") { newWindow.sheets.isEmpty }
            try await wait("Save enabled after applying template") {
                element("workflow-editor-save", in: newWindow).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-editor-save", in: newWindow)))
            try await wait("Second save captured") { savedPayloads.count == 2 }
            #expect(savedPayloads[1].0.workingDirectory == "/Users/alice/ctrlx")
            #expect(savedPayloads[1].1 == nil)
        }

        @Test
        func startViewBlocksStrictMismatchUntilConfirmedAndSendsFingerprint() async throws {
            enableAccessibility()
            let hostID = UUID()
            let dev = makeInstance(hostID: hostID, name: "Dev", paneID: "%1", directory: "/Users/alice/ctrlx")
            let rev = makeInstance(hostID: hostID, name: "Rev", paneID: "%2", directory: "/Users/alice/ctrlx/.worktrees/perf")
            var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "performance")
            def.bind(dev.target, to: devRole)
            def.bind(rev.target, to: revRole)
            let expectedCheck = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [dev, rev], homeDirectory: "/Users/alice")

            var receivedFingerprints: [String?] = []
            let endpoint = AgentWorkflowEndpoint(
                id: "local",
                name: "This Mac",
                connected: { true },
                supported: { true },
                supportsDirectoryGuard: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = def
                case .catalog:
                    response.instances = .init(items: [dev, rev], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case let .start(_, _, reqID, expires, _, _, _, _, _, _, fp):
                    receivedFingerprints.append(fp)
                    let run = AgentWorkflowRun(id: reqID, definition: def, instances: [dev, rev], createdAt: Date(), authorizationExpiresAt: expires)
                    response.run = .init(run, currentInstances: [dev, rev])
                default:
                    break
                }
                return response
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: def.id,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ))
            window.orderBack(nil)
            defer { window.close() }

            // Warning banner and confirmation toggle appear; Start is initially disabled.
            try await wait("Directory warning and confirmation toggle appear") {
                element("workflow-directory-warning", in: window) != nil
                    && element("workflow-start-confirm-directory-mismatch", in: window) != nil
            }
            let warningBanner = try #require(element("workflow-directory-warning", in: window))
            #expect(containsText("Roles are in different directories", in: warningBanner))
            #expect(containsText("Choose Agents in the same directory or confirm running across different directories below.", in: warningBanner))
            #expect(!containsText("Developer: /Users/alice/ctrlx", in: warningBanner))
            #expect(!containsText("Reviewer: /Users/alice/ctrlx/.worktrees/perf", in: warningBanner))
            let devRoleDir = try #require(element("workflow-role-directory-\(devRole)", in: window))
            let revRoleDir = try #require(element("workflow-role-directory-\(revRole)", in: window))
            #expect(containsText("~/ctrlx", in: devRoleDir))
            #expect(containsText("~/ctrlx/.worktrees/perf", in: revRoleDir))
            let startButton = try #require(element("workflow-start-confirm", in: window))
            #expect(!isEnabled(startButton))

            // Checking confirmation enables Start and sends the exact fingerprint.
            let toggle = try #require(element("workflow-start-confirm-directory-mismatch", in: window))
            _ = press(toggle)
            try await wait("Start button enabled after confirmation") { isEnabled(startButton) }
            _ = press(startButton)
            try await wait("Start request sent with fingerprint") { receivedFingerprints.count == 1 }
            #expect(receivedFingerprints.first == expectedCheck.fingerprint)
        }

        @Test
        func startViewAllowsNonStrictReleaseWarningWithoutToggleAndBlocksLegacyHostStrictMismatch() async throws {
            enableAccessibility()
            let hostID = UUID()
            let dev = makeInstance(hostID: hostID, name: "Builder", paneID: "%1", directory: "/Users/alice/app")
            let pub = makeInstance(hostID: hostID, name: "Publisher", paneID: "%2", directory: "/Users/alice/publisher")
            var (releaseDef, r1, r2) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "release")
            releaseDef.bind(dev.target, to: r1)
            releaseDef.bind(pub.target, to: r2)

            var releaseStarts = 0
            let modernEndpoint = AgentWorkflowEndpoint(
                id: "modern",
                name: "Modern Mac",
                connected: { true },
                supported: { true },
                supportsDirectoryGuard: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = releaseDef
                case .catalog: response.instances = .init(items: [dev, pub], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case let .start(_, _, reqID, expires, _, _, _, _, _, _, fp):
                    #expect(fp == nil)
                    releaseStarts += 1
                    let run = AgentWorkflowRun(id: reqID, definition: releaseDef, instances: [dev, pub], createdAt: Date(), authorizationExpiresAt: expires)
                    response.run = .init(run, currentInstances: [dev, pub])
                default: break
                }
                return response
            }

            let window1 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window1.isReleasedWhenClosed = false
            window1.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: modernEndpoint,
                hostID: hostID,
                definitionID: releaseDef.id,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ))
            window1.orderBack(nil)
            defer { window1.close() }

            // Release shows warning banner, no confirmation toggle, and Start is enabled immediately.
            try await wait("Release warning appears") { element("workflow-directory-warning", in: window1) != nil }
            #expect(element("workflow-start-confirm-directory-mismatch", in: window1) == nil)
            let releaseStartButton = try #require(element("workflow-start-confirm", in: window1))
            #expect(isEnabled(releaseStartButton))
            _ = press(releaseStartButton)
            try await wait("Release started without extra confirmation") { releaseStarts == 1 }

            // Legacy Host (`supportsDirectoryGuard == false`): strict feature mismatch blocks Start with no bypass toggle!
            var (featureDef, f1, f2) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
            featureDef.bind(dev.target, to: f1)
            featureDef.bind(pub.target, to: f2)

            let legacyEndpoint = AgentWorkflowEndpoint(
                id: "legacy",
                name: "Old Mac",
                connected: { true },
                supported: { true },
                supportsDirectoryGuard: { false },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = featureDef
                case .catalog: response.instances = .init(items: [dev, pub], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                default: break
                }
                return response
            }

            // Saving a target directory to a legacy Host fails closed before sending.
            var targetedDef = featureDef
            targetedDef.workingDirectory = "/Users/alice/app"
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await legacyEndpoint.request(.save(targetedDef, expectedRevision: nil), hostID: hostID)
            }

            let window2 = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window2.isReleasedWhenClosed = false
            window2.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: legacyEndpoint,
                hostID: hostID,
                definitionID: featureDef.id,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ))
            window2.orderBack(nil)
            defer { window2.close() }

            try await wait("Legacy Host directory block notice appears") {
                element("workflow-start-legacy-host-directory-block", in: window2) != nil
            }
            #expect(element("workflow-start-confirm-directory-mismatch", in: window2) == nil)
            let legacyStartButton = try #require(element("workflow-start-confirm", in: window2))
            #expect(!isEnabled(legacyStartButton))
        }

        @Test
        func startViewHandlesHostDirectoryMismatchRejectionAfterDirectoryDrift() async throws {
            enableAccessibility()
            let hostID = UUID()
            let dev = makeInstance(hostID: hostID, name: "Dev", paneID: "%1", directory: "/Users/alice/ctrlx")
            var rev = makeInstance(hostID: hostID, name: "Rev", paneID: "%2", directory: "/Users/alice/ctrlx")
            var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
            def.bind(dev.target, to: devRole)
            def.bind(rev.target, to: revRole)

            var drifted = false
            var startCount = 0
            var receivedFingerprints: [String?] = []
            let endpoint = AgentWorkflowEndpoint(
                id: "drift",
                name: "This Mac",
                connected: { true },
                supported: { true },
                supportsDirectoryGuard: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = def
                case .catalog:
                    response.instances = .init(items: [dev, rev], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case let .start(_, _, reqID, expires, _, _, _, _, _, _, fp):
                    startCount += 1
                    receivedFingerprints.append(fp)
                    if !drifted {
                        // Simulate Rev `cd`-ing right before Host start!
                        drifted = true
                        rev.workingDirectory = "/Users/alice/ctrlx/.worktrees/drifted"
                        let check = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [dev, rev], homeDirectory: "/Users/alice").boundedForWire()
                        response.startRejection = AgentWorkflowStartRejection(check.rejectionMessage(), directoryMismatch: check)
                    } else {
                        let expected = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [dev, rev], homeDirectory: "/Users/alice")
                        #expect(fp == expected.fingerprint)
                        let run = AgentWorkflowRun(id: reqID, definition: def, instances: [dev, rev], createdAt: Date(), authorizationExpiresAt: expires)
                        response.run = .init(run, currentInstances: [dev, rev])
                    }
                default:
                    break
                }
                return response
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: def.id,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ))
            window.orderBack(nil)
            defer { window.close() }

            // Initially aligned -> Start is enabled.
            try await wait("Initially aligned Start button enabled") {
                element("workflow-start-confirm", in: window).map(isEnabled) == true
            }
            let startButton = try #require(element("workflow-start-confirm", in: window))
            _ = press(startButton)

            // Host rejects -> warning + confirmation toggle appear and Start is disabled until confirmed.
            try await wait("Host rejection reveals mismatch banner and confirmation toggle") {
                startCount == 1
                    && element("workflow-start-rejection", in: window) != nil
                    && element("workflow-start-confirm-directory-mismatch", in: window) != nil
            }
            #expect(!isEnabled(startButton))
            #expect(containsText(".worktrees/drifted", in: window))

            // Confirm and start again -> succeeds with drifted fingerprint.
            let toggle = try #require(element("workflow-start-confirm-directory-mismatch", in: window))
            _ = press(toggle)
            try await wait("Start re-enabled after confirming drifted mismatch") { isEnabled(startButton) }
            _ = press(startButton)
            try await wait("Second start succeeds") { startCount == 2 }
            #expect(receivedFingerprints[0] == nil)
            #expect(receivedFingerprints[1] != nil)
        }

        @Test
        func startViewResetsConfirmationWhenRoleReassignedAndAutoCreateNewRoomInheritsWorkflowTarget() async throws {
            enableAccessibility()
            let hostID = UUID()
            let dev = makeInstance(hostID: hostID, name: "Dev", paneID: "%1", directory: "/Users/alice/ctrlx")
            let revB = makeInstance(hostID: hostID, name: "RevB", paneID: "%2", directory: "/Users/alice/ctrlx/.worktrees/b")
            let revC = makeInstance(hostID: hostID, name: "RevC", paneID: "%3", directory: "/Users/alice/ctrlx/.worktrees/c")
            var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
            def.bind(dev.target, to: devRole)
            def.bind(revB.target, to: revRole)

            let endpoint = AgentWorkflowEndpoint(
                id: "rebind",
                name: "This Mac",
                connected: { true },
                supported: { true },
                supportsDirectoryGuard: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = def
                case .catalog: response.instances = .init(items: [dev, revB, revC], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .launchCatalog:
                    response.launchCatalog = .init(
                        engines: [.init(id: "codex", name: "Codex")],
                        sessions: []
                    )
                default: break
                }
                return response
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: def.id,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ))
            window.orderBack(nil)
            defer { window.close() }

            // Confirm mismatch with RevB, then rebind Reviewer to RevC -> confirmation resets & Start disables again!
            try await wait("Initial mismatch toggle appears") {
                element("workflow-start-confirm-directory-mismatch", in: window) != nil
            }
            let startButton = try #require(element("workflow-start-confirm", in: window))
            _ = try press(#require(element("workflow-start-confirm-directory-mismatch", in: window)))
            try await wait("Start enabled after confirming B") { isEnabled(startButton) }

            _ = try press(#require(element("workflow-role-agent-\(revRole)", in: window)))
            try await wait("Agent picker lists RevC") {
                element("workflow-choose-agent-\(revC.id)", in: window) != nil
            }
            _ = try press(#require(element("workflow-choose-agent-\(revC.id)", in: window)))
            try await wait("Confirmation resets after changing role to RevC") {
                !isEnabled(startButton)
            }

            // Auto-create `.newRoom` allows saving blank role workingDirectory when workflow target is set.
            var savedSpec: AgentWorkflowAgentLaunchSpec?
            let autoWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 960), styleMask: .titled, backing: .buffered, defer: false)
            autoWindow.isReleasedWhenClosed = false
            autoWindow.contentView = NSHostingView(rootView: AgentWorkflowAutoCreateRoleView(
                endpoint: endpoint,
                hostID: hostID,
                role: .init(agentInstanceID: revRole, name: "Reviewer"),
                initial: .init(pluginID: "codex", destination: .newRoom, workingDirectory: nil),
                workflowWorkingDirectory: "/Users/alice/ctrlx"
            ) { savedSpec = $0 })
            autoWindow.orderBack(nil)
            defer { autoWindow.close() }

            try await wait("Auto-create Save enabled with inherited workflow target") {
                element("workflow-autocreate-save", in: autoWindow).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-autocreate-save", in: autoWindow)))
            try await wait("Auto-create spec saved with nil role dir") { savedSpec != nil }
            #expect(savedSpec?.destination == .newRoom)
            #expect(savedSpec?.workingDirectory == nil)
        }

        @Test
        func legacyHostStartViewBlocksDuringLoadingAndCatalogErrorUntilRetrySucceeds() async throws {
            enableAccessibility()
            let hostID = UUID()
            let dev = makeInstance(hostID: hostID, name: "Dev", paneID: "%1", directory: "/Users/alice/ctrlx")
            let rev = makeInstance(hostID: hostID, name: "Rev", paneID: "%2", directory: "/Users/alice/ctrlx/.worktrees/perf")
            var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
            def.bind(dev.target, to: devRole)
            def.bind(rev.target, to: revRole)

            var catalogGate: CheckedContinuation<[AgentWorkflowInstance], Error>?
            var catalogCalls = 0
            let legacyEndpoint = AgentWorkflowEndpoint(
                id: "legacy-loading",
                name: "Old Mac",
                connected: { true },
                supported: { true },
                supportsDirectoryGuard: { false },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = def
                case .catalog:
                    catalogCalls += 1
                    if catalogCalls == 1 {
                        let loaded = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[AgentWorkflowInstance], Error>) in
                            catalogGate = cont
                        }
                        response.instances = .init(items: loaded, nextOffset: nil)
                    } else {
                        response.instances = .init(items: [dev, rev], nextOffset: nil)
                    }
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                default:
                    break
                }
                return response
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: legacyEndpoint,
                hostID: hostID,
                definitionID: def.id,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ))
            window.orderBack(nil)
            defer { window.close() }

            // 1. While catalog is still loading on legacy Host, Start is DISABLED (R2).
            try await wait("Legacy loading pending notice appears") {
                catalogGate != nil
                    && element("workflow-start-legacy-host-directory-pending", in: window) != nil
            }
            let startButton = try #require(element("workflow-start-confirm", in: window))
            #expect(!isEnabled(startButton))

            // 2. If catalog fails on legacy Host, Start stays DISABLED and Retry button appears (R2).
            catalogGate?.resume(throwing: AgentWorkflowError("Catalog timeout"))
            catalogGate = nil
            try await wait("Retry directory check button appears after failure") {
                element("workflow-start-retry-directory-check", in: window) != nil
            }
            #expect(!isEnabled(startButton))

            // 3. Retrying loads mismatched directories -> transitions to legacy cross-directory block (Start still disabled).
            _ = try press(#require(element("workflow-start-retry-directory-check", in: window)))
            try await wait("Legacy cross-directory block appears after retry") {
                element("workflow-start-legacy-host-directory-block", in: window) != nil
            }
            #expect(!isEnabled(startButton))
        }

        @Test
        func startViewRefreshClearsStaleDirectoryRejectionOnRecoveryAndUpdatesOnSecondDrift() async throws {
            enableAccessibility()
            let hostID = UUID()
            let dev = makeInstance(hostID: hostID, name: "Dev", paneID: "%1", directory: "/Users/alice/ctrlx")
            var rev = makeInstance(hostID: hostID, name: "Rev", paneID: "%2", directory: "/Users/alice/ctrlx")
            var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
            def.bind(dev.target, to: devRole)
            def.bind(rev.target, to: revRole)

            var phase = 0
            let endpoint = AgentWorkflowEndpoint(
                id: "r5-refresh",
                name: "This Mac",
                connected: { true },
                supported: { true },
                supportsDirectoryGuard: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = def
                case .catalog:
                    response.instances = .init(items: [dev, rev], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .start:
                    if phase == 0 {
                        // First start: Host detects Rev drifted to `/worktrees/b`.
                        phase = 1
                        rev.workingDirectory = "/Users/alice/ctrlx/.worktrees/b"
                        let check = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [dev, rev], homeDirectory: "/Users/alice").boundedForWire()
                        response.startRejection = AgentWorkflowStartRejection(check.rejectionMessage(), directoryMismatch: check)
                    } else {
                        let run = AgentWorkflowRun(id: UUID(), definition: def, instances: [dev, rev], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
                        response.run = .init(run, currentInstances: [dev, rev])
                    }
                default:
                    break
                }
                return response
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: def.id,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ))
            window.orderBack(nil)
            defer { window.close() }

            // Initially aligned A/A -> click Start -> Host rejects with A/B.
            try await wait("Initial Start enabled") { element("workflow-start-confirm", in: window).map(isEnabled) == true }
            let startButton = try #require(element("workflow-start-confirm", in: window))
            _ = press(startButton)
            try await wait("Host A/B rejection and refresh button appear") {
                element("workflow-start-rejection", in: window) != nil
                    && element("workflow-start-confirm-directory-mismatch", in: window) != nil
                    && element("workflow-start-refresh-directories", in: window) != nil
            }
            #expect(!isEnabled(startButton))

            // 1. User checks confirm for A/B, then Rev drifts again to A/C and user refreshes directories ->
            //    stale rejection & confirmation clear, fresh A/C mismatch appears, Start is disabled again!
            _ = try press(#require(element("workflow-start-confirm-directory-mismatch", in: window)))
            try await wait("Start enabled for A/B") { isEnabled(startButton) }
            rev.workingDirectory = "/Users/alice/ctrlx/.worktrees/c"
            _ = try press(#require(element("workflow-start-refresh-directories", in: window)))
            try await wait("Fresh A/C mismatch appears and stale rejection/confirmation cleared") {
                element("workflow-start-rejection", in: window) == nil
                    && containsText(".worktrees/c", in: window)
                    && !isEnabled(startButton)
            }

            // 2. Rev recovers back to original `/Users/alice/ctrlx` (A/A) and user refreshes directories ->
            //    must NOT revert to stale A/B rejection snapshot; warning clears and Start becomes enabled!
            rev.workingDirectory = "/Users/alice/ctrlx"
            _ = try press(#require(element("workflow-start-refresh-directories", in: window)))
            try await wait("Recovered A/A clears warning and re-enables Start") {
                element("workflow-directory-warning", in: window) == nil
                    && element("workflow-start-confirm-directory-mismatch", in: window) == nil
                    && isEnabled(startButton)
            }
        }

        @Test
        func startViewRecoversCleanlyWhenConfirmedMismatchDriftsToUnseenAlignedDirectory() async throws {
            enableAccessibility()
            let hostID = UUID()
            var dev = makeInstance(hostID: hostID, name: "Dev", paneID: "%1", directory: "/Users/alice/a")
            var rev = makeInstance(hostID: hostID, name: "Rev", paneID: "%2", directory: "/Users/alice/b")
            var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
            def.bind(dev.target, to: devRole)
            def.bind(rev.target, to: revRole)

            var starts = 0
            var receivedFingerprints: [String?] = []
            let endpoint = AgentWorkflowEndpoint(
                id: "r4-cc-ui",
                name: "This Mac",
                connected: { true },
                supported: { true },
                supportsDirectoryGuard: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = def
                case .catalog:
                    response.instances = .init(items: [dev, rev], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case let .start(_, _, reqID, expires, _, _, _, _, _, _, fp):
                    starts += 1
                    receivedFingerprints.append(fp)
                    if starts == 1 {
                        // Both roles moved to unseen aligned `/Users/alice/c` -> Host rejects stale A/B confirmation!
                        dev.workingDirectory = "/Users/alice/c"
                        rev.workingDirectory = "/Users/alice/c"
                        let latest = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [dev, rev], homeDirectory: "/Users/alice").boundedForWire()
                        response.startRejection = AgentWorkflowStartRejection(
                            "Role working directories changed after confirmation. Review the updated directories before starting.",
                            directoryMismatch: latest
                        )
                    } else {
                        #expect(fp == nil)
                        let run = AgentWorkflowRun(id: reqID, definition: def, instances: [dev, rev], createdAt: Date(), authorizationExpiresAt: expires)
                        response.run = .init(run, currentInstances: [dev, rev])
                    }
                default:
                    break
                }
                return response
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: def.id,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ))
            window.orderBack(nil)
            defer { window.close() }

            try await wait("Initial A/B confirmation toggle appears") {
                element("workflow-start-confirm-directory-mismatch", in: window) != nil
            }
            let startButton = try #require(element("workflow-start-confirm", in: window))
            _ = try press(#require(element("workflow-start-confirm-directory-mismatch", in: window)))
            try await wait("Start enabled after confirming A/B") { isEnabled(startButton) }
            _ = press(startButton)

            // Host rejects with aligned C/C -> rejection shown, updated C/C shown, no cross-directory toggle, Start ready for explicit retry!
            try await wait("Aligned C/C rejection displays new directory and enables explicit restart") {
                starts == 1
                    && element("workflow-start-rejection", in: window) != nil
                    && element("workflow-start-confirm-directory-mismatch", in: window) == nil
                    && containsText("/Users/alice/c", in: window)
                    && isEnabled(startButton)
            }
            _ = press(startButton)
            try await wait("Explicit restart on aligned C/C succeeds without stale fingerprint") { starts == 2 }
            #expect(receivedFingerprints[0] != nil)
            #expect(receivedFingerprints[1] == nil)
        }

        @Test
        func startViewBlocksRestartWhenPostRejectionRefreshFailsUntilManualRefreshShowsUpdatedDirectories() async throws {
            enableAccessibility()
            let hostID = UUID()
            var dev = makeInstance(hostID: hostID, name: "Dev", paneID: "%1", directory: "/Users/alice/a")
            var rev = makeInstance(hostID: hostID, name: "Rev", paneID: "%2", directory: "/Users/alice/b")
            var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
            def.bind(dev.target, to: devRole)
            def.bind(rev.target, to: revRole)

            var catalogCalls = 0
            var starts = 0
            var receivedFingerprints: [String?] = []
            let endpoint = AgentWorkflowEndpoint(
                id: "r5-refresh-fail",
                name: "This Mac",
                connected: { true },
                supported: { true },
                supportsDirectoryGuard: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = def
                case .catalog:
                    catalogCalls += 1
                    if catalogCalls == 2 {
                        throw AgentWorkflowError("Transient catalog failure")
                    }
                    response.instances = .init(items: [dev, rev], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case let .start(_, _, reqID, expires, _, _, _, _, _, _, fp):
                    starts += 1
                    receivedFingerprints.append(fp)
                    if starts == 1 {
                        dev.workingDirectory = "/Users/alice/c"
                        rev.workingDirectory = "/Users/alice/c"
                        let latest = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [dev, rev], homeDirectory: "/Users/alice").boundedForWire()
                        response.startRejection = AgentWorkflowStartRejection(
                            "Role working directories changed after confirmation. Review the updated directories before starting.",
                            directoryMismatch: latest
                        )
                    } else {
                        #expect(fp == nil)
                        let run = AgentWorkflowRun(id: reqID, definition: def, instances: [dev, rev], createdAt: Date(), authorizationExpiresAt: expires)
                        response.run = .init(run, currentInstances: [dev, rev])
                    }
                default:
                    break
                }
                return response
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: def.id,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ))
            window.orderBack(nil)
            defer { window.close() }

            // 1. Confirm A/B and click Start -> Host rejects with aligned C/C, AND post-rejection auto-refresh fails.
            try await wait("Initial A/B toggle appears") {
                element("workflow-start-confirm-directory-mismatch", in: window) != nil
            }
            let startButton = try #require(element("workflow-start-confirm", in: window))
            _ = try press(#require(element("workflow-start-confirm-directory-mismatch", in: window)))
            try await wait("Start enabled after confirming A/B") { isEnabled(startButton) }
            _ = press(startButton)

            // 2. While auto-refresh failed, UI still shows stale A/B -> Start MUST stay DISABLED and require manual refresh (R5).
            try await wait("Refresh-required notice appears with Start disabled") {
                starts == 1
                    && catalogCalls == 2
                    && element("workflow-start-rejection", in: window) != nil
                    && element("workflow-start-directory-refresh-required", in: window) != nil
                    && element("workflow-start-refresh-directories", in: window) != nil
            }
            #expect(!isEnabled(startButton))
            #expect(!containsText("/Users/alice/c", in: window))

            // 3. User clicks Refresh directories -> catalog #3 succeeds, UI displays live `/Users/alice/c`, and Start re-enables!
            _ = try press(#require(element("workflow-start-refresh-directories", in: window)))
            try await wait("Manual refresh displays C/C and re-enables Start") {
                catalogCalls == 3
                    && element("workflow-start-directory-refresh-required", in: window) == nil
                    && element("workflow-start-rejection", in: window) == nil
                    && containsText("/Users/alice/c", in: window)
                    && isEnabled(startButton)
            }
            _ = press(startButton)
            try await wait("Start succeeds after reviewing live C/C") { starts == 2 }
            #expect(receivedFingerprints[0] != nil)
            #expect(receivedFingerprints[1] == nil)
        }

        @Test
        func startViewRoomDirectoryDriftRefreshesLiveCatalogDisplaysActualDirectoryAndConfirmsStart() async throws {
            enableAccessibility()
            let hostID = UUID()
            let roomIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let roomRef = AgentWorkflowSessionReference(roomIdentity)
            let dev = makeInstance(hostID: hostID, name: "Dev", paneID: "%1", directory: "/Users/alice/a")
            var (def, devRole, revRole) = makeTwoRoleDefinition(hostID: hostID, scenarioID: "feature")
            def.bind(dev.target, to: devRole)
            def.setLaunchSpec(.init(pluginID: "codex", destination: .existingRoom, session: roomRef), for: revRole)

            var roomDir = "/Users/alice/a"
            var launchCatalogRefreshFlags: [Bool] = []
            var starts = 0
            var receivedFingerprints: [String?] = []
            let endpoint = AgentWorkflowEndpoint(
                id: "r5-room-drift",
                name: "This Mac",
                connected: { true },
                supported: { true },
                supportsDirectoryGuard: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = def
                case .catalog:
                    response.instances = .init(items: [dev], nextOffset: nil)
                case let .launchCatalog(_, _, refresh):
                    launchCatalogRefreshFlags.append(refresh)
                    response.launchCatalog = .init(
                        engines: [],
                        sessions: [.init(name: "target-room", identity: roomIdentity, directory: roomDir)]
                    )
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case let .start(_, _, reqID, expires, _, _, _, _, _, _, fp):
                    starts += 1
                    receivedFingerprints.append(fp)
                    if starts == 1 {
                        // Simulate linked-window / Room directory now resolving to `/Users/alice/b`.
                        roomDir = "/Users/alice/b"
                        let mismatch = AgentWorkflowDirectoryCheck.evaluate(
                            definition: def,
                            instances: [dev],
                            sessionDirectories: [roomRef: roomDir],
                            homeDirectory: "/Users/alice"
                        ).boundedForWire()
                        response.startRejection = AgentWorkflowStartRejection(mismatch.rejectionMessage(), directoryMismatch: mismatch)
                    } else {
                        let expected = AgentWorkflowDirectoryCheck.evaluate(
                            definition: def,
                            instances: [dev],
                            sessionDirectories: [roomRef: roomDir],
                            homeDirectory: "/Users/alice"
                        )
                        #expect(fp == expected.fingerprint)
                        var run = AgentWorkflowRun(
                            id: reqID,
                            definition: def,
                            instances: [dev],
                            createdAt: Date(),
                            authorizationExpiresAt: expires
                        )
                        run.pinnedAutoCreateDirectories = [revRole: "/Users/alice/b"]
                        response.run = .init(run, currentInstances: [dev])
                    }
                default:
                    break
                }
                return response
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: def.id,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ))
            window.orderBack(nil)
            defer { window.close() }

            // 1. Initial load aligned A/A -> Start enabled, launchCatalog requested with `refresh: true`.
            try await wait("Initial aligned Room start enabled") {
                !launchCatalogRefreshFlags.isEmpty
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
            }
            #expect(launchCatalogRefreshFlags.allSatisfy { $0 })

            // 2. Click Start -> Host rejects with A vs B -> post-rejection refresh fetches live `/Users/alice/b` and shows toggle!
            let startButton = try #require(element("workflow-start-confirm", in: window))
            _ = press(startButton)
            try await wait("Post-rejection refresh displays actual Room directory B and confirmation toggle") {
                starts == 1
                    && launchCatalogRefreshFlags.count >= 2
                    && element("workflow-start-rejection", in: window) != nil
                    && element("workflow-start-confirm-directory-mismatch", in: window) != nil
                    && containsText("/Users/alice/b", in: window)
            }
            #expect(launchCatalogRefreshFlags.allSatisfy { $0 })
            #expect(!isEnabled(startButton))

            // 3. Confirm A vs B and start -> succeeds with exact fingerprint.
            _ = try press(#require(element("workflow-start-confirm-directory-mismatch", in: window)))
            try await wait("Start re-enabled after confirming Room directory B") { isEnabled(startButton) }
            _ = press(startButton)
            try await wait("Confirmed Room start succeeds") { starts == 2 }
            #expect(receivedFingerprints[0] == nil)
            #expect(receivedFingerprints[1] != nil)
        }

        @Test
        func directoryWarningBannerHidesPerRolePathsOnlyInStartContextWhileKeepingTargetAndOtherContexts() async throws {
            enableAccessibility()
            let check = AgentWorkflowDirectoryCheck(
                targetDirectory: "/Users/alice/ctrlx",
                normalizedTargetDirectory: "/Users/alice/ctrlx",
                roles: [
                    .init(
                        roleID: UUID(),
                        roleName: "Developer",
                        source: .boundAgent,
                        rawDirectory: "/Users/alice/ctrlx/.worktrees/workflow",
                        normalizedDirectory: "/Users/alice/ctrlx/.worktrees/workflow",
                        differsFromTarget: true,
                        differsFromPeers: true
                    ),
                    .init(
                        roleID: UUID(),
                        roleName: "Reviewer",
                        source: .unresolved,
                        rawDirectory: nil,
                        normalizedDirectory: nil,
                        differsFromTarget: false,
                        differsFromPeers: false
                    ),
                ],
                distinctDirectories: ["/Users/alice/ctrlx/.worktrees/workflow"],
                isStrictScenario: true,
                deviatesFromTargetDirectory: true,
                hasCrossRoleMismatch: false,
                hasUnresolvedRoles: true,
                fingerprint: "fp-test"
            )

            func makeWindow(context: AgentWorkflowDirectoryWarningBanner.Context) -> NSWindow {
                let window = NSWindow(
                    contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 320),
                    styleMask: .titled,
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: AgentWorkflowDirectoryWarningBanner(check: check, context: context))
                window.orderBack(nil)
                return window
            }

            let startWindow = makeWindow(context: .start)
            defer { startWindow.close() }
            try await wait("Start banner renders") { element("workflow-directory-warning", in: startWindow) != nil }
            let startBanner = try #require(element("workflow-directory-warning", in: startWindow))
            #expect(containsText("Role directories differ from workflow target", in: startBanner))
            #expect(containsText("Target: /Users/alice/ctrlx", in: startBanner))
            #expect(containsText("Choose Agents in the same directory or confirm running across different directories below.", in: startBanner))
            #expect(!containsText("Developer: /Users/alice/ctrlx/.worktrees/workflow", in: startBanner))
            #expect(!containsText("Reviewer: Directory unknown (resolved on Host)", in: startBanner))

            for context in [AgentWorkflowDirectoryWarningBanner.Context.editor, .detail] {
                let window = makeWindow(context: context)
                defer { window.close() }
                try await wait("Banner renders for \(context)") { element("workflow-directory-warning", in: window) != nil }
                let banner = try #require(element("workflow-directory-warning", in: window))
                #expect(containsText("Role directories differ from workflow target", in: banner))
                #expect(containsText("Target: /Users/alice/ctrlx", in: banner))
                #expect(containsText("Developer: /Users/alice/ctrlx/.worktrees/workflow", in: banner))
                #expect(containsText("Reviewer: Directory unknown (resolved on Host)", in: banner))
            }
        }
    }
#endif

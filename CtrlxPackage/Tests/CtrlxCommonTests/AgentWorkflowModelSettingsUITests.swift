#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxCommon

    @MainActor
    @Suite(.serialized)
    struct AgentWorkflowModelSettingsUITests {
        private func element(_ id: String, in root: Any) -> NSObject? {
            guard let object = root as? NSObject else { return nil }
            let selector = NSSelectorFromString("accessibilityIdentifier")
            if object.responds(to: selector), object.perform(selector)?.takeUnretainedValue() as? String == id {
                return object
            }
            let children = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: children), let values = object.perform(children)?.takeUnretainedValue() as? [Any] {
                for child in values {
                    if let result = element(id, in: child) {
                        return result
                    }
                }
            }
            if let view = object as? NSView {
                for child in view.subviews {
                    if let result = element(id, in: child) {
                        return result
                    }
                }
            }
            return nil
        }

        private func action(_ name: String, on object: NSObject) -> Bool {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector), let method = object.method(for: selector) else { return false }
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }

        private func waitFor(_ id: String, window: NSWindow, enabled: Bool? = nil) async throws -> NSObject {
            for _ in 0..<100 {
                for current in [window] + window.sheets {
                    if let value = element(id, in: current), enabled == nil || action("isAccessibilityEnabled", on: value) == enabled {
                        return value
                    }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw AgentWorkflowError("Missing model control: \(id)")
        }

        @Test(arguments: ["apply", "cancel", "inherit", "stale"])
        func modelSheetPreservesOverridesUntilConfirmedAndRejectsAChangedAgent(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let instance = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 42, processRuntimeID: "runtime", workspacePane: .init(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "conversation", displayName: "Agent", workingDirectory: "/fixture", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)
            let override = AgentModelSelection(model: "special", effort: "high")
            var selected: AgentModelSelection? = override
            var reads = 0
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                #expect(request.expectedHostID == hostID)
                guard case let .models(id, refresh) = request.operation else { throw AgentWorkflowError("Unexpected model request") }
                #expect(id == instance.id && !refresh)
                reads += 1
                var response = AgentWorkflowResponse(hostID: hostID)
                response.modelSnapshot = .init(runtimeID: mode == "stale" ? "replacement" : instance.processRuntimeID, models: [.init(id: "default", name: "Default", efforts: ["low"], defaultEffort: "low"), .init(id: "special", name: "Special", efforts: ["medium", "high"], defaultEffort: "medium")], selection: .init(model: "default", effort: "low"), unavailableReason: nil)
                return response
            }
            let hosting = NSHostingView(rootView: AgentWorkflowModelSettings(endpoint: endpoint, hostID: hostID, instance: instance, selection: Binding(get: { selected }, set: { selected = $0 })).padding())
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 600, height: 500), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            #expect(try action("accessibilityPerformPress", on: await waitFor("workflow-model-open", window: window, enabled: true)))
            for _ in 0..<100 where reads == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(reads == 1 && selected == override)
            for _ in 0..<100 where window.sheets.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            let sheet = try #require(window.sheets.first)
            sheet.setContentSize(.init(width: 480, height: 650))
            try await Task.sleep(for: .milliseconds(100))
            let topControl = try await waitFor("workflow-model-inherit", window: window)
            let topBounds = try frame(topControl)
            #expect(sheet.frame.maxY - topBounds.maxY < 100)
            let target = mode == "apply" ? "workflow-model-apply" : mode == "inherit" ? "workflow-model-inherit" : "workflow-model-cancel"
            if mode == "stale" {
                _ = try await waitFor("workflow-model-apply", window: window, enabled: false)
            }
            #expect(try action("accessibilityPerformPress", on: await waitFor(target, window: window, enabled: true)))
            for _ in 0..<100 where !window.sheets.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(selected == (mode == "inherit" ? nil : override))
            #expect(window.sheets.isEmpty)
        }

        private func frame(_ object: NSObject) throws -> CGRect {
            let selector = NSSelectorFromString("accessibilityFrame")
            let method = try #require(object.method(for: selector))
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(object, selector)
        }

        @Test
        func autoCreateRoleViewPreservesEffortWhenModelCatalogIsUnavailable() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let role = AgentWorkflowParticipant(agentInstanceID: UUID(), name: "Reviewer")
            let initial = AgentWorkflowAgentLaunchSpec(
                pluginID: "codex",
                modelSelection: .init(model: "gpt-5.4", effort: "high"),
                destination: .newRoom,
                workingDirectory: "/work/repo"
            )
            var savedSpec: AgentWorkflowAgentLaunchSpec?
            var modelQueries = 0
            let endpoint = AgentWorkflowEndpoint(id: "autocreate-r12", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                guard case let .launchCatalog(pluginID, _, _) = request.operation else {
                    throw AgentWorkflowError("Unexpected operation")
                }
                if pluginID != nil {
                    modelQueries += 1
                }
                response.launchCatalog = .init(
                    engines: [.init(id: "codex", name: "Codex", providers: [], defaultProviderID: nil, supportsLaunchModelSelection: true)],
                    sessions: [],
                    models: nil,
                    modelsUnavailableReason: "Model probe temporarily unavailable."
                )
                return response
            }
            let hosting = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: endpoint,
                    hostID: hostID,
                    role: role,
                    initial: initial
                ) { savedSpec = $0 }
            })
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            for _ in 0..<100 where window.sheets.isEmpty || modelQueries == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            _ = try await waitFor("workflow-autocreate-preserved-effort", window: window)
            let saveButton = try await waitFor("workflow-autocreate-save", window: window, enabled: true)
            #expect(action("accessibilityPerformPress", on: saveButton))
            for _ in 0..<100 where savedSpec == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(savedSpec?.modelSelection == .init(model: "gpt-5.4", effort: "high"))
            #expect(savedSpec?.workingDirectory == "/work/repo")
        }

        private func allTexts(in root: Any) -> [String] {
            guard let object = root as? NSObject else { return [] }
            var found: [String] = []
            for name in ["accessibilityValue", "accessibilityTitle", "accessibilityLabel"] {
                let selector = NSSelectorFromString(name)
                if object.responds(to: selector), let text = object.perform(selector)?.takeUnretainedValue() as? String, !text.isEmpty {
                    found.append(text)
                }
            }
            let children = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: children), let values = object.perform(children)?.takeUnretainedValue() as? [Any] {
                for child in values {
                    found.append(contentsOf: allTexts(in: child))
                }
            }
            if let view = object as? NSView {
                for child in view.subviews {
                    found.append(contentsOf: allTexts(in: child))
                }
            }
            return found
        }

        @Test
        func autoCreateModelCopyAndConfigurationDetailDisplayAutoCreateRoles() async throws {
            // R16 + R18: Auto-create step model settings must clearly state it inherits the
            // Agent's current settings, and configuration detail must show auto-create roles
            // as Auto-create rather than "Agent unavailable" while still marking missing bound roles.
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let spec = AgentWorkflowAgentLaunchSpec(
                pluginID: "codex",
                modelSelection: .init(model: "gpt-5.4", effort: "low"),
                destination: .newRoom,
                workingDirectory: "/work/repo"
            )

            // Part 1 (R16): Step model settings for an auto-create role.
            var selection: AgentModelSelection? = nil
            let modelEndpoint = AgentWorkflowEndpoint(id: "r16-model", name: "Host", connected: { true }, supported: { true }) { _ in
                var response = AgentWorkflowResponse(hostID: hostID)
                response.launchCatalog = .init(
                    engines: [.init(id: "codex", name: "Codex", providers: [], defaultProviderID: nil, supportsLaunchModelSelection: true)],
                    sessions: [],
                    models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "high"], defaultEffort: "low")]
                )
                return response
            }
            let modelHost = NSHostingView(rootView: AgentWorkflowModelSettings(
                endpoint: modelEndpoint,
                hostID: hostID,
                instance: nil,
                launchSpec: spec,
                selection: Binding(get: { selection }, set: { selection = $0 })
            ).padding())
            let modelWindow = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: .titled, backing: .buffered, defer: false)
            modelWindow.isReleasedWhenClosed = false
            modelWindow.contentView = modelHost
            modelWindow.orderBack(nil)
            defer { modelWindow.close() }

            let openButton = try await waitFor("workflow-model-open", window: modelWindow, enabled: true)
            let inlineTexts = allTexts(in: modelWindow)
            #expect(inlineTexts.contains(where: { $0.contains("Uses the Agent's current model and effort") }))
            #expect(!inlineTexts.contains(where: { $0.contains("Uses the auto-created Agent's launch settings") }))
            #expect(action("accessibilityPerformPress", on: openButton))
            let inheritButton = try await waitFor("workflow-model-inherit", window: modelWindow, enabled: true)
            let inheritTexts = allTexts(in: inheritButton)
            #expect(inheritTexts.contains("Use current Agent settings"))
            #expect(!inheritTexts.contains("Use launch model settings"))
            _ = try action("accessibilityPerformPress", on: await waitFor("workflow-model-cancel", window: modelWindow, enabled: true))

            // Part 2 (R18): Configuration detail shows Auto-create role cleanly and marks missing bound role unavailable.
            let devRole = UUID(), revRole = UUID()
            let devNode = AgentWorkflowNode(name: "Develop", agentInstanceID: devRole)
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
            var definition = AgentWorkflowDefinition(
                name: "Config Detail Auto-Create",
                hostID: hostID,
                nodes: [devNode, revNode],
                edges: [.init(source: devNode.id, target: revNode.id)],
                entryNodeID: devNode.id,
                participants: [
                    .init(agentInstanceID: devRole, name: "Developer"),
                    .init(agentInstanceID: revRole, name: "Reviewer"),
                ]
            )
            definition.usesRoles = true
            definition.bind(.init(hostID: hostID, windowID: UUID(), paneID: UUID()), to: devRole)
            definition.setLaunchSpec(spec, for: revRole)

            var catalogReads = 0
            let detailEndpoint = AgentWorkflowEndpoint(id: "r18-detail", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = definition
                case .catalog:
                    catalogReads += 1
                    response.instances = .init(items: [], nextOffset: nil)
                default:
                    break
                }
                return response
            }
            let detailHost = NSHostingView(rootView: NavigationStack {
                AgentWorkflowConfigurationView(
                    endpoint: detailEndpoint,
                    hostID: hostID,
                    definitionID: definition.id,
                    openAgent: { _ in },
                    createAgent: nil
                )
            })
            let detailWindow = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 640, height: 760), styleMask: .titled, backing: .buffered, defer: false)
            detailWindow.isReleasedWhenClosed = false
            detailWindow.contentView = detailHost
            detailWindow.orderBack(nil)
            defer { detailWindow.close() }

            for _ in 0..<100 where catalogReads == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            let revRoleRow = try await waitFor("workflow-configuration-role-\(revRole)", window: detailWindow)
            let devRoleRow = try await waitFor("workflow-configuration-role-\(devRole)", window: detailWindow)
            let revStepRow = try await waitFor("workflow-configuration-step-\(revNode.id)", window: detailWindow)
            let devStepRow = try await waitFor("workflow-configuration-step-\(devNode.id)", window: detailWindow)
            for _ in 0..<100 where !allTexts(in: devRoleRow).contains("Agent unavailable") {
                try await Task.sleep(for: .milliseconds(20))
            }
            let revRoleTexts = allTexts(in: revRoleRow)
            let devRoleTexts = allTexts(in: devRoleRow)
            let revStepTexts = allTexts(in: revStepRow)
            let devStepTexts = allTexts(in: devStepRow)
            #expect(revRoleTexts.contains(where: { $0.contains("Auto-create ·") }))
            #expect(!revRoleTexts.contains("Agent unavailable"))
            #expect(revStepTexts.contains(where: { $0.contains("Auto-create ·") }))
            #expect(!revStepTexts.contains("Agent unavailable"))
            #expect(devRoleTexts.contains("Agent unavailable"))
            #expect(devStepTexts.contains("Agent unavailable"))
        }
    }
#endif

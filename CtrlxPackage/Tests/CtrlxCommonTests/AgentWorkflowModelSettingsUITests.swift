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
                guard case let .launchCatalog(pluginID, _, _, _) = request.operation else {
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
            var selection: AgentModelSelection?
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

        @Test("R03: Workflow auto-create and step model pickers resolve target workingDirectory and forward it in launchCatalog requests")
        func r03WorkflowModelCatalogTracksEffectiveWorkingDirectoryAndPassesItToHost() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let paneA = WorkspacePaneIdentity(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let paneB = WorkspacePaneIdentity(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let sessionA = AgentWorkflowSessionReference(paneA)
            let sessionB = AgentWorkflowSessionReference(paneB)
            let sessions: [AgentWorkflowLaunchCatalog.Session] = [
                .init(name: "Room A", identity: paneA, directory: "/work/room-a"),
                .init(name: "Room B", identity: paneB, directory: "/work/room-b"),
            ]

            // 1. Pure directory precedence & reload key logic for AgentWorkflowAutoCreateRoleView.
            #expect(AgentWorkflowAutoCreateRoleView.effectiveModelWorkingDirectory(
                roleWorkingDirectory: "/work/override",
                workflowWorkingDirectory: "/work/workflow",
                destination: .existingRoom,
                selectedSession: sessionA,
                sessions: sessions,
                followedWorkingDirectory: "/work/followed"
            ) == "/work/override")
            #expect(AgentWorkflowAutoCreateRoleView.effectiveModelWorkingDirectory(
                roleWorkingDirectory: "   ",
                workflowWorkingDirectory: "/work/workflow",
                destination: .existingRoom,
                selectedSession: sessionA,
                sessions: sessions,
                followedWorkingDirectory: "/work/followed"
            ) == "/work/workflow")
            #expect(AgentWorkflowAutoCreateRoleView.effectiveModelWorkingDirectory(
                roleWorkingDirectory: "",
                workflowWorkingDirectory: nil,
                destination: .existingRoom,
                selectedSession: sessionB,
                sessions: sessions,
                followedWorkingDirectory: "/work/followed"
            ) == "/work/room-b")
            #expect(AgentWorkflowAutoCreateRoleView.effectiveModelWorkingDirectory(
                roleWorkingDirectory: "",
                workflowWorkingDirectory: nil,
                destination: .followBoundRole,
                selectedSession: nil,
                sessions: sessions,
                followedWorkingDirectory: "/work/followed"
            ) == "/work/followed")
            #expect(AgentWorkflowAutoCreateRoleView.effectiveModelWorkingDirectory(
                roleWorkingDirectory: "",
                workflowWorkingDirectory: nil,
                destination: .newRoom,
                selectedSession: sessionA,
                sessions: sessions,
                followedWorkingDirectory: "/work/followed"
            ) == nil)

            // Reload key changes on directory edits when using Engine default (providerID == nil),
            // and stays stable across directory edits when an explicit providerID is chosen.
            let autoDirA = AgentWorkflowAutoCreateRoleView.modelLoadTaskID(
                pluginID: "codex", providerID: nil, effectiveDirectory: "/work/room-a", reloadToken: 0
            )
            let autoDirB = AgentWorkflowAutoCreateRoleView.modelLoadTaskID(
                pluginID: "codex", providerID: nil, effectiveDirectory: "/work/room-b", reloadToken: 0
            )
            #expect(autoDirA != autoDirB)
            let explicitDirA = AgentWorkflowAutoCreateRoleView.modelLoadTaskID(
                pluginID: "codex", providerID: "openai", effectiveDirectory: "/work/room-a", reloadToken: 0
            )
            let explicitDirB = AgentWorkflowAutoCreateRoleView.modelLoadTaskID(
                pluginID: "codex", providerID: "openai", effectiveDirectory: "/work/room-b", reloadToken: 0
            )
            #expect(explicitDirA == explicitDirB)

            // 2. Pure directory resolution for AgentWorkflowModelSettings (editor step model & followed role).
            let devRole = UUID(), revRole = UUID()
            let devNode = AgentWorkflowNode(name: "Develop", agentInstanceID: devRole)
            let revNode = AgentWorkflowNode(name: "Review", agentInstanceID: revRole)
            var definition = AgentWorkflowDefinition(
                name: "Bound Catalog",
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
            let devInstance = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 100, processRuntimeID: "rt-1",
                workspacePane: paneA, paneID: "%1", conversationID: "conv-1", displayName: "Dev",
                workingDirectory: "/work/bound-dev", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            definition.bind(devInstance.target, to: devRole)
            definition.setLaunchSpec(.init(pluginID: "codex", destination: .followBoundRole), for: revRole)
            #expect(AgentWorkflowModelSettings.followedWorkingDirectory(
                for: revRole, in: definition, instances: [devInstance], sessionDirectories: [:]
            ) == "/work/bound-dev")
            #expect(AgentWorkflowModelSettings.resolvedLaunchWorkingDirectory(
                for: revRole, in: definition, instances: [devInstance], sessionDirectories: [:]
            ) == "/work/bound-dev")

            definition.setLaunchSpec(.init(pluginID: "codex", destination: .existingRoom, session: sessionB), for: revRole)
            #expect(AgentWorkflowModelSettings.resolvedLaunchWorkingDirectory(
                for: revRole, in: definition, instances: [devInstance], sessionDirectories: [sessionB: "/work/room-b"]
            ) == "/work/room-b")
            // Falls back to live instance directory for that session if sessionDirectories isn't loaded yet.
            let roomBInstance = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 101, processRuntimeID: "rt-2",
                workspacePane: paneB, paneID: "%2", conversationID: "conv-2", displayName: "Other",
                workingDirectory: "/work/room-b-live", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            #expect(AgentWorkflowModelSettings.resolvedLaunchWorkingDirectory(
                for: revRole, in: definition, instances: [devInstance, roomBInstance], sessionDirectories: [:]
            ) == "/work/room-b-live")

            // 3. Live AgentWorkflowAutoCreateRoleView forwards workingDirectory in `.launchCatalog`.
            var autoCreateRequests: [(pluginID: String?, providerID: String?, workingDirectory: String?)] = []
            let autoEndpoint = AgentWorkflowEndpoint(id: "r03-autocreate", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case let .launchCatalog(pluginID, providerID, _, workingDirectory) = request.operation {
                    autoCreateRequests.append((pluginID, providerID, workingDirectory))
                    response.launchCatalog = .init(
                        engines: [.init(id: "codex", name: "Codex", providers: [.init(id: "openai", name: "OpenAI")], defaultProviderID: nil, supportsLaunchModelSelection: true)],
                        sessions: sessions,
                        models: workingDirectory == "/work/bound-dir"
                            ? [.init(id: "bound-only", name: "Bound Only", efforts: ["high"], defaultEffort: "high")]
                            : [.init(id: "global-only", name: "Global Only", efforts: ["high"], defaultEffort: "high")]
                    )
                }
                return response
            }
            let autoHost = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: autoEndpoint,
                    hostID: hostID,
                    role: .init(agentInstanceID: revRole, name: "Reviewer"),
                    initial: .init(pluginID: "codex", destination: .followBoundRole),
                    followedWorkingDirectory: "/work/bound-dir"
                ) { _ in }
            })
            let autoWindow = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            autoWindow.isReleasedWhenClosed = false
            autoWindow.contentView = autoHost
            autoWindow.orderBack(nil)
            defer { autoWindow.close() }
            for _ in 0..<100 where !autoCreateRequests.contains(where: { $0.pluginID == "codex" && $0.workingDirectory == "/work/bound-dir" }) {
                try await Task.sleep(for: .milliseconds(20))
            }
            let matchedAutoCreate = autoCreateRequests.contains {
                $0.pluginID == "codex" && $0.providerID == nil && $0.workingDirectory == "/work/bound-dir"
            }
            #expect(matchedAutoCreate)

            // 4. Live AgentWorkflowModelSettings forwards launchWorkingDirectory in `.launchCatalog`.
            var stepRequests: [(pluginID: String?, providerID: String?, workingDirectory: String?)] = []
            var stepSelection: AgentModelSelection?
            let stepEndpoint = AgentWorkflowEndpoint(id: "r03-step-model", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case let .launchCatalog(pluginID, providerID, _, workingDirectory) = request.operation {
                    stepRequests.append((pluginID, providerID, workingDirectory))
                    response.launchCatalog = .init(
                        engines: [.init(id: "codex", name: "Codex", providers: [], defaultProviderID: nil, supportsLaunchModelSelection: true)],
                        sessions: sessions,
                        models: [.init(id: "bound-only", name: "Bound Only", efforts: ["high"], defaultEffort: "high")]
                    )
                }
                return response
            }
            let stepHost = NSHostingView(rootView: AgentWorkflowModelSettings(
                endpoint: stepEndpoint,
                hostID: hostID,
                instance: nil,
                launchSpec: .init(pluginID: "codex", destination: .followBoundRole),
                launchWorkingDirectory: "/work/bound-step",
                selection: Binding(get: { stepSelection }, set: { stepSelection = $0 })
            ).padding())
            let stepWindow = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: .titled, backing: .buffered, defer: false)
            stepWindow.isReleasedWhenClosed = false
            stepWindow.contentView = stepHost
            stepWindow.orderBack(nil)
            defer { stepWindow.close() }
            let openBtn = try await waitFor("workflow-model-open", window: stepWindow, enabled: true)
            #expect(action("accessibilityPerformPress", on: openBtn))
            for _ in 0..<100 where !stepRequests.contains(where: { $0.pluginID == "codex" && $0.workingDirectory == "/work/bound-step" }) {
                try await Task.sleep(for: .milliseconds(20))
            }
            let matchedStepRequest = stepRequests.contains {
                $0.pluginID == "codex" && $0.providerID == nil && $0.workingDirectory == "/work/bound-step"
            }
            #expect(matchedStepRequest)
            _ = try action("accessibilityPerformPress", on: await waitFor("workflow-model-cancel", window: stepWindow, enabled: true))
        }

        @MainActor
        @Observable
        fileprivate final class DirectoryBox {
            var directory: String?
            init(_ directory: String?) { self.directory = directory }
        }

        @MainActor
        private struct DynamicStepModelHost: View {
            let box: DirectoryBox
            let endpoint: AgentWorkflowEndpoint
            let hostID: UUID
            let spec: AgentWorkflowAgentLaunchSpec
            @Binding var selection: AgentModelSelection?

            var body: some View {
                AgentWorkflowModelSettings(
                    endpoint: endpoint,
                    hostID: hostID,
                    instance: nil,
                    launchSpec: spec,
                    launchWorkingDirectory: box.directory,
                    selection: $selection
                ).padding()
            }
        }

        @MainActor
        private struct DynamicAutoCreateHost: View {
            let box: DirectoryBox
            let endpoint: AgentWorkflowEndpoint
            let hostID: UUID
            let role: AgentWorkflowParticipant
            let initial: AgentWorkflowAgentLaunchSpec
            let onSave: (AgentWorkflowAgentLaunchSpec?) -> Void

            var body: some View {
                Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                    AgentWorkflowAutoCreateRoleView(
                        endpoint: endpoint,
                        hostID: hostID,
                        role: role,
                        initial: initial,
                        followedWorkingDirectory: box.directory,
                        onSave: onSave
                    )
                }
            }
        }

        @Test("R03 (Round 2): Step model sheet refreshes on delayed workingDirectory, drops stale responses, clears stale candidates on failure, and Auto-create clears stale candidates while keeping draft")
        func r03Round2DelayedDirectoryRefreshesStepModelAndAutoCreateClearsStaleModels() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()

            // --- Case 3a: Step model opens with nil directory -> loads global-only -> delayed directory arrives -> reloads & submits bound-only ---
            let boxA = DirectoryBox(nil)
            var selectionA: AgentModelSelection?
            var requestedDirsA: [String?] = []
            let endpointA = AgentWorkflowEndpoint(id: "r03-r2-step-a", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case let .launchCatalog(_, _, _, dir) = request.operation {
                    requestedDirsA.append(dir)
                    response.launchCatalog = .init(
                        engines: [.init(id: "codex", name: "Codex", providers: [], defaultProviderID: nil, supportsLaunchModelSelection: true)],
                        sessions: [],
                        models: dir == "/work/bound"
                            ? [.init(id: "bound-only", name: "Bound Only", efforts: ["high"], defaultEffort: "high")]
                            : [.init(id: "global-only", name: "Global Only", efforts: ["low"], defaultEffort: "low")]
                    )
                }
                return response
            }
            let hostA = NSHostingView(rootView: DynamicStepModelHost(
                box: boxA,
                endpoint: endpointA,
                hostID: hostID,
                spec: .init(pluginID: "codex", destination: .followBoundRole),
                selection: Binding(get: { selectionA }, set: { selectionA = $0 })
            ))
            let winA = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: .titled, backing: .buffered, defer: false)
            winA.isReleasedWhenClosed = false
            winA.contentView = hostA
            winA.orderBack(nil)
            defer { winA.close() }

            #expect(action("accessibilityPerformPress", on: try await waitFor("workflow-model-open", window: winA, enabled: true)))
            _ = try await waitFor("workflow-model-apply", window: winA, enabled: true)
            #expect(requestedDirsA == [nil])

            // Delayed room directory arrives while sheet is open.
            boxA.directory = "/work/bound"
            for _ in 0..<100 where !requestedDirsA.contains("/work/bound") {
                try await Task.sleep(for: .milliseconds(20))
            }
            let applyBtnA = try await waitFor("workflow-model-apply", window: winA, enabled: true)
            #expect(action("accessibilityPerformPress", on: applyBtnA))
            for _ in 0..<100 where selectionA == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(selectionA == .init(model: "bound-only", effort: "high"))

            // --- Case 3b: Slow nil-directory response returning AFTER bound-directory response must NOT overwrite bound-only ---
            let boxB = DirectoryBox(nil)
            var selectionB: AgentModelSelection?
            var slowNilContinuation: CheckedContinuation<AgentWorkflowResponse, Never>?
            var boundCompleted = false
            let endpointB = AgentWorkflowEndpoint(id: "r03-r2-step-b", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case let .launchCatalog(_, _, _, dir) = request.operation {
                    if dir == nil {
                        return await withCheckedContinuation { cont in
                            slowNilContinuation = cont
                        }
                    }
                    response.launchCatalog = .init(
                        engines: [.init(id: "codex", name: "Codex", providers: [], defaultProviderID: nil, supportsLaunchModelSelection: true)],
                        sessions: [],
                        models: [.init(id: "bound-only", name: "Bound Only", efforts: ["high"], defaultEffort: "high")]
                    )
                    boundCompleted = true
                }
                return response
            }
            let hostB = NSHostingView(rootView: DynamicStepModelHost(
                box: boxB,
                endpoint: endpointB,
                hostID: hostID,
                spec: .init(pluginID: "codex", destination: .followBoundRole),
                selection: Binding(get: { selectionB }, set: { selectionB = $0 })
            ))
            let winB = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: .titled, backing: .buffered, defer: false)
            winB.isReleasedWhenClosed = false
            winB.contentView = hostB
            winB.orderBack(nil)
            defer { winB.close() }

            #expect(action("accessibilityPerformPress", on: try await waitFor("workflow-model-open", window: winB, enabled: true)))
            for _ in 0..<100 where slowNilContinuation == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            boxB.directory = "/work/bound"
            for _ in 0..<100 where !boundCompleted {
                try await Task.sleep(for: .milliseconds(20))
            }
            _ = try await waitFor("workflow-model-apply", window: winB, enabled: true)

            // Resume stale nil-directory request late with `global-only`; it must be ignored.
            var staleResp = AgentWorkflowResponse(hostID: hostID)
            staleResp.launchCatalog = .init(
                engines: [.init(id: "codex", name: "Codex", providers: [], defaultProviderID: nil, supportsLaunchModelSelection: true)],
                sessions: [],
                models: [.init(id: "global-only", name: "Global Only", efforts: ["low"], defaultEffort: "low")]
            )
            slowNilContinuation?.resume(returning: staleResp)
            try await Task.sleep(for: .milliseconds(80))

            #expect(action("accessibilityPerformPress", on: try await waitFor("workflow-model-apply", window: winB, enabled: true)))
            for _ in 0..<100 where selectionB == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(selectionB == .init(model: "bound-only", effort: "high"))

            // --- Case 3c: Directory changes to failing catalog -> stale candidates cleared & Apply disabled ---
            let boxC = DirectoryBox("/work/bound")
            var selectionC: AgentModelSelection?
            let endpointC = AgentWorkflowEndpoint(id: "r03-r2-step-c", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case let .launchCatalog(_, _, _, dir) = request.operation {
                    if dir == "/work/broken" {
                        throw AgentWorkflowError("Bound catalog unavailable")
                    }
                    response.launchCatalog = .init(
                        engines: [.init(id: "codex", name: "Codex", providers: [], defaultProviderID: nil, supportsLaunchModelSelection: true)],
                        sessions: [],
                        models: [.init(id: "bound-only", name: "Bound Only", efforts: ["high"], defaultEffort: "high")]
                    )
                }
                return response
            }
            let hostC = NSHostingView(rootView: DynamicStepModelHost(
                box: boxC,
                endpoint: endpointC,
                hostID: hostID,
                spec: .init(pluginID: "codex", destination: .followBoundRole),
                selection: Binding(get: { selectionC }, set: { selectionC = $0 })
            ))
            let winC = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: .titled, backing: .buffered, defer: false)
            winC.isReleasedWhenClosed = false
            winC.contentView = hostC
            winC.orderBack(nil)
            defer { winC.close() }

            #expect(action("accessibilityPerformPress", on: try await waitFor("workflow-model-open", window: winC, enabled: true)))
            _ = try await waitFor("workflow-model-apply", window: winC, enabled: true)

            boxC.directory = "/work/broken"
            for _ in 0..<100 where !allTexts(in: winC).contains(where: { $0.contains("Bound catalog unavailable") }) {
                try await Task.sleep(for: .milliseconds(20))
            }
            _ = try await waitFor("workflow-model-apply", window: winC, enabled: false)
            _ = try action("accessibilityPerformPress", on: await waitFor("workflow-model-cancel", window: winC, enabled: true))

            // --- Case 3d (Preserved): Explicit providerID does not re-query on directory updates & keeps initial saved selection ---
            let boxD = DirectoryBox(nil)
            var selectionD: AgentModelSelection? = .init(model: "saved-explicit", effort: "high")
            var explicitCalls = 0
            let endpointD = AgentWorkflowEndpoint(id: "r03-r2-step-d", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case .launchCatalog = request.operation {
                    explicitCalls += 1
                    response.launchCatalog = .init(
                        engines: [.init(id: "codex", name: "Codex", providers: [.init(id: "openai", name: "OpenAI")], defaultProviderID: nil, supportsLaunchModelSelection: true)],
                        sessions: [],
                        models: [
                            .init(id: "saved-explicit", name: "Saved Explicit", efforts: ["low", "high"], defaultEffort: "low"),
                            .init(id: "other", name: "Other", efforts: ["low"], defaultEffort: "low"),
                        ]
                    )
                }
                return response
            }
            let hostD = NSHostingView(rootView: DynamicStepModelHost(
                box: boxD,
                endpoint: endpointD,
                hostID: hostID,
                spec: .init(pluginID: "codex", providerID: "openai", destination: .followBoundRole),
                selection: Binding(get: { selectionD }, set: { selectionD = $0 })
            ))
            let winD = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: .titled, backing: .buffered, defer: false)
            winD.isReleasedWhenClosed = false
            winD.contentView = hostD
            winD.orderBack(nil)
            defer { winD.close() }

            #expect(action("accessibilityPerformPress", on: try await waitFor("workflow-model-open", window: winD, enabled: true)))
            _ = try await waitFor("workflow-model-apply", window: winD, enabled: true)
            #expect(explicitCalls == 1)
            boxD.directory = "/work/bound"
            try await Task.sleep(for: .milliseconds(80))
            #expect(explicitCalls == 1)
            #expect(action("accessibilityPerformPress", on: try await waitFor("workflow-model-apply", window: winD, enabled: true)))
            #expect(selectionD == .init(model: "saved-explicit", effort: "high"))

            // --- Case 4 (R03 P3): Auto-create role clears old directory candidates on directory change failure while preserving saved draft ---
            let autoBox = DirectoryBox("/work/dir-a")
            var savedAutoSpec: AgentWorkflowAgentLaunchSpec?
            let autoRole = AgentWorkflowParticipant(agentInstanceID: UUID(), name: "Reviewer")
            let autoEndpoint = AgentWorkflowEndpoint(id: "r03-r2-autocreate", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case let .launchCatalog(pluginID, _, _, dir) = request.operation {
                    if pluginID != nil, dir == "/work/dir-b" {
                        throw AgentWorkflowError("Dir B catalog failed")
                    }
                    response.launchCatalog = .init(
                        engines: [.init(id: "codex", name: "Codex", providers: [.init(id: "openai", name: "OpenAI")], defaultProviderID: nil, supportsLaunchModelSelection: true)],
                        sessions: [],
                        models: pluginID != nil
                            ? [.init(id: "dir-a-only", name: "Dir A Only", efforts: ["low"], defaultEffort: "low")]
                            : nil
                    )
                }
                return response
            }
            let autoHost = NSHostingView(rootView: DynamicAutoCreateHost(
                box: autoBox,
                endpoint: autoEndpoint,
                hostID: hostID,
                role: autoRole,
                initial: .init(
                    pluginID: "codex",
                    modelSelection: .init(model: "dir-a-only", effort: "low"),
                    destination: .followBoundRole
                ),
                onSave: { savedAutoSpec = $0 }
            ))
            let autoWin = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            autoWin.isReleasedWhenClosed = false
            autoWin.contentView = autoHost
            autoWin.orderBack(nil)
            defer { autoWin.close() }

            // Wait until dir-a-only is loaded and selected (so Picker shows "Dir A Only", NOT "Configured · dir-a-only").
            for _ in 0..<100 where !allTexts(in: autoWin).contains(where: { $0.contains("Dir A Only") }) {
                try await Task.sleep(for: .milliseconds(20))
            }

            // Switch to dir-b which fails: old `dir-a-only` option must be cleared from `models` (falling back
            // to the preserved draft label `Configured · dir-a-only` + preserved effort), and Save keeps the draft.
            autoBox.directory = "/work/dir-b"
            for _ in 0..<100 where !allTexts(in: autoWin).contains(where: { $0.contains("Dir B catalog failed") }) {
                try await Task.sleep(for: .milliseconds(20))
            }
            let textsAfterFailure = allTexts(in: autoWin)
            #expect(!textsAfterFailure.contains("Dir A Only"))
            #expect(element("workflow-autocreate-preserved-effort", in: autoWin) != nil)
            let saveBtn = try await waitFor("workflow-autocreate-save", window: autoWin, enabled: true)
            #expect(action("accessibilityPerformPress", on: saveBtn))
            for _ in 0..<100 where savedAutoSpec == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(savedAutoSpec?.modelSelection == .init(model: "dir-a-only", effort: "low"))
        }

        @Test("R03 (Round 3): Provisional catalog during initial Existing Room or Follow Bound Role directory resolution never overwrites saved effort")
        func r03Round3ExistingRoomInitialDirectoryResolutionPreservesSavedEffort() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let roomPane = WorkspacePaneIdentity(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let roomRef = AgentWorkflowSessionReference(roomPane)
            let roomSessions: [AgentWorkflowLaunchCatalog.Session] = [
                .init(name: "Bound Room", identity: roomPane, directory: "/work/bound"),
            ]
            let engines: [AgentWorkflowLaunchCatalog.Engine] = [
                .init(id: "codex", name: "Codex", providers: [.init(id: "openai", name: "OpenAI")], defaultProviderID: nil, supportsLaunchModelSelection: true),
            ]
            let provisionalLowOnly = [AgentModelOption(id: "M", name: "Model M", efforts: ["low"], defaultEffort: "low")]
            let boundLowAndHigh = [AgentModelOption(id: "M", name: "Model M", efforts: ["low", "high"], defaultEffort: "low")]

            // --- Case A: Existing Room initial `nil` response returns sessions + M(low), then bound request returns M(low, high) ---
            var requestedDirsA: [String?] = []
            var savedA: AgentWorkflowAgentLaunchSpec?
            let endpointA = AgentWorkflowEndpoint(id: "r03-r3-existing-ok", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case let .launchCatalog(pluginID, _, _, dir) = request.operation {
                    if pluginID == nil {
                        // Delay initial catalog slightly so the provisional `loadModels(dir: nil)` response lands first.
                        try await Task.sleep(for: .milliseconds(60))
                        response.launchCatalog = .init(engines: engines, sessions: roomSessions)
                    } else {
                        requestedDirsA.append(dir)
                        response.launchCatalog = .init(
                            engines: engines,
                            sessions: roomSessions,
                            models: dir == "/work/bound" ? boundLowAndHigh : provisionalLowOnly
                        )
                    }
                }
                return response
            }
            let hostA = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: endpointA,
                    hostID: hostID,
                    role: .init(agentInstanceID: UUID(), name: "Reviewer"),
                    initial: .init(
                        pluginID: "codex",
                        modelSelection: .init(model: "M", effort: "high"),
                        destination: .existingRoom,
                        session: roomRef
                    )
                ) { savedA = $0 }
            })
            let winA = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            winA.isReleasedWhenClosed = false
            winA.contentView = hostA
            winA.orderBack(nil)
            defer { winA.close() }

            for _ in 0..<100 where !requestedDirsA.contains("/work/bound") {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(80))
            let saveBtnA = try await waitFor("workflow-autocreate-save", window: winA, enabled: true)
            #expect(action("accessibilityPerformPress", on: saveBtnA))
            for _ in 0..<100 where savedA == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(requestedDirsA.contains(nil))
            #expect(requestedDirsA.contains("/work/bound"))
            #expect(savedA?.modelSelection == .init(model: "M", effort: "high"))

            // --- Case B: Existing Room initial `nil` response returns sessions + M(low), then bound request FAILS ---
            var requestedDirsB: [String?] = []
            var savedB: AgentWorkflowAgentLaunchSpec?
            let endpointB = AgentWorkflowEndpoint(id: "r03-r3-existing-fail", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case let .launchCatalog(pluginID, _, _, dir) = request.operation {
                    if pluginID == nil {
                        try await Task.sleep(for: .milliseconds(60))
                        response.launchCatalog = .init(engines: engines, sessions: roomSessions)
                    } else {
                        requestedDirsB.append(dir)
                        if dir == "/work/bound" {
                            throw AgentWorkflowError("Bound room model probe failed")
                        }
                        response.launchCatalog = .init(
                            engines: engines,
                            sessions: roomSessions,
                            models: provisionalLowOnly
                        )
                    }
                }
                return response
            }
            let hostB = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: endpointB,
                    hostID: hostID,
                    role: .init(agentInstanceID: UUID(), name: "Reviewer"),
                    initial: .init(
                        pluginID: "codex",
                        modelSelection: .init(model: "M", effort: "high"),
                        destination: .existingRoom,
                        session: roomRef
                    )
                ) { savedB = $0 }
            })
            let winB = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            winB.isReleasedWhenClosed = false
            winB.contentView = hostB
            winB.orderBack(nil)
            defer { winB.close() }

            for _ in 0..<100 where !allTexts(in: winB).contains(where: { $0.contains("Bound room model probe failed") }) {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(element("workflow-autocreate-preserved-effort", in: winB) != nil)
            let saveBtnB = try await waitFor("workflow-autocreate-save", window: winB, enabled: true)
            #expect(action("accessibilityPerformPress", on: saveBtnB))
            for _ in 0..<100 where savedB == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(requestedDirsB.contains(nil))
            #expect(requestedDirsB.contains("/work/bound"))
            #expect(savedB?.modelSelection == .init(model: "M", effort: "high"))

            // --- Case C (Sibling): Follow Bound Role where followedWorkingDirectory arrives after provisional M(low) response ---
            let followBox = DirectoryBox(nil)
            var requestedDirsC: [String?] = []
            var savedC: AgentWorkflowAgentLaunchSpec?
            let endpointC = AgentWorkflowEndpoint(id: "r03-r3-follow-delayed", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case let .launchCatalog(pluginID, _, _, dir) = request.operation {
                    if pluginID != nil {
                        requestedDirsC.append(dir)
                    }
                    response.launchCatalog = .init(
                        engines: engines,
                        sessions: roomSessions,
                        models: pluginID == nil ? nil : (dir == "/work/bound" ? boundLowAndHigh : provisionalLowOnly)
                    )
                }
                return response
            }
            let hostC = NSHostingView(rootView: DynamicAutoCreateHost(
                box: followBox,
                endpoint: endpointC,
                hostID: hostID,
                role: .init(agentInstanceID: UUID(), name: "Reviewer"),
                initial: .init(
                    pluginID: "codex",
                    modelSelection: .init(model: "M", effort: "high"),
                    destination: .followBoundRole
                ),
                onSave: { savedC = $0 }
            ))
            let winC = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            winC.isReleasedWhenClosed = false
            winC.contentView = hostC
            winC.orderBack(nil)
            defer { winC.close() }

            for _ in 0..<100 where !requestedDirsC.contains(nil) {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(60))
            followBox.directory = "/work/bound"
            for _ in 0..<100 where !requestedDirsC.contains("/work/bound") {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(60))
            let saveBtnC = try await waitFor("workflow-autocreate-save", window: winC, enabled: true)
            #expect(action("accessibilityPerformPress", on: saveBtnC))
            for _ in 0..<100 where savedC == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(savedC?.modelSelection == .init(model: "M", effort: "high"))
        }

        @MainActor
        private final class EffortMenuSelector: NSObject {
            let targetTitle: String
            var selected = false
            var openedCount = 0
            var seenTitles: [String] = []
            init(_ targetTitle: String) { self.targetTitle = targetTitle }

            @objc
            func opened(_ notification: Notification) {
                guard let menu = notification.object as? NSMenu else { return }
                openedCount += 1
                seenTitles = menu.items.map(\.title)
                if let index = menu.items.firstIndex(where: { $0.title == targetTitle }) {
                    selected = true
                    menu.performActionForItem(at: index)
                }
                menu.cancelTrackingWithoutAnimation()
            }
        }

        private func selectMenuOption(_ title: String, on control: NSObject) async throws {
            let selector = EffortMenuSelector(title)
            NotificationCenter.default.addObserver(
                selector,
                selector: #selector(EffortMenuSelector.opened(_:)),
                name: NSMenu.didBeginTrackingNotification,
                object: nil
            )
            defer { NotificationCenter.default.removeObserver(selector) }
            _ = action("accessibilityPerformPress", on: control)
            if !selector.selected {
                _ = action("accessibilityPerformShowMenu", on: control)
            }
            try await Task.sleep(for: .milliseconds(50))
            #expect(selector.selected, "Expected menu option '\(title)' (opened=\(selector.openedCount), seen=\(selector.seenTitles))")
        }

        @Test("R03 (Round 4): Model with empty efforts exposes saved effort for clearing to nil in both Auto-create and Step model sheets while hiding Picker when effort is already nil")
        func r03Round4EmptyEffortsModelExposesSavedEffortAndAllowsClearingToDefault() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let roomPane = WorkspacePaneIdentity(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let roomRef = AgentWorkflowSessionReference(roomPane)
            let roomSessions: [AgentWorkflowLaunchCatalog.Session] = [
                .init(name: "Bound Room", identity: roomPane, directory: "/work/bound"),
            ]
            let engines: [AgentWorkflowLaunchCatalog.Engine] = [
                .init(id: "claude-code", name: "Claude Code", providers: [.init(id: "anthropic", name: "Anthropic")], defaultProviderID: nil, supportsLaunchModelSelection: true),
            ]
            let provisionalLowOnly = [AgentModelOption(id: "M", name: "Model M", efforts: ["low"], defaultEffort: "low")]
            let boundNoEfforts = [AgentModelOption(id: "M", name: "Model M", efforts: [], defaultEffort: nil)]

            // --- Part 1: Auto-create role transitions from provisional M(low) to bound M(efforts: []) with saved M/high ---
            var requestedDirs: [String?] = []
            var savedAuto: AgentWorkflowAgentLaunchSpec?
            let autoEndpoint = AgentWorkflowEndpoint(id: "r03-r4-auto-empty-efforts", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case let .launchCatalog(pluginID, _, _, dir) = request.operation {
                    if pluginID == nil {
                        try await Task.sleep(for: .milliseconds(60))
                        response.launchCatalog = .init(engines: engines, sessions: roomSessions)
                    } else {
                        requestedDirs.append(dir)
                        response.launchCatalog = .init(
                            engines: engines,
                            sessions: roomSessions,
                            models: dir == "/work/bound" ? boundNoEfforts : provisionalLowOnly
                        )
                    }
                }
                return response
            }
            let autoHost = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: autoEndpoint,
                    hostID: hostID,
                    role: .init(agentInstanceID: UUID(), name: "Reviewer"),
                    initial: .init(
                        pluginID: "claude-code",
                        modelSelection: .init(model: "M", effort: "high"),
                        destination: .existingRoom,
                        session: roomRef
                    )
                ) { savedAuto = $0 }
            })
            let autoWin = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            autoWin.isReleasedWhenClosed = false
            autoWin.contentView = autoHost
            autoWin.orderBack(nil)
            defer { autoWin.close() }

            for _ in 0..<100 where !requestedDirs.contains("/work/bound") {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(60))
            let autoEffortPicker = try await waitFor("workflow-autocreate-effort", window: autoWin, enabled: true)
            #expect(allTexts(in: autoWin).contains("Configured · high"))

            // User clears saved effort back to "Use engine default" (`nil`), then saves.
            try await selectMenuOption("Use engine default", on: autoEffortPicker)
            for _ in 0..<50 where element("workflow-autocreate-effort", in: autoWin) != nil || autoWin.sheets.contains(where: { element("workflow-autocreate-effort", in: $0) != nil }) {
                try await Task.sleep(for: .milliseconds(20))
            }
            let autoSaveBtn = try await waitFor("workflow-autocreate-save", window: autoWin, enabled: true)
            #expect(action("accessibilityPerformPress", on: autoSaveBtn))
            for _ in 0..<100 where savedAuto == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(savedAuto?.modelSelection == .init(model: "M", effort: nil))

            // --- Part 2 (Sibling): Step model sheet with M(efforts: []) and saved M/high exposes Effort Picker so user can clear to nil ---
            var stepSelection: AgentModelSelection? = .init(model: "M", effort: "high")
            let stepEndpoint = AgentWorkflowEndpoint(id: "r03-r4-step-empty-efforts", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case .launchCatalog = request.operation {
                    response.launchCatalog = .init(
                        engines: engines,
                        sessions: roomSessions,
                        models: boundNoEfforts
                    )
                }
                return response
            }
            let stepHost = NSHostingView(rootView: AgentWorkflowModelSettings(
                endpoint: stepEndpoint,
                hostID: hostID,
                instance: nil,
                launchSpec: .init(pluginID: "claude-code", destination: .newRoom, workingDirectory: "/work/bound"),
                launchWorkingDirectory: "/work/bound",
                selection: Binding(get: { stepSelection }, set: { stepSelection = $0 })
            ).padding())
            let stepWin = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: .titled, backing: .buffered, defer: false)
            stepWin.isReleasedWhenClosed = false
            stepWin.contentView = stepHost
            stepWin.orderBack(nil)
            defer { stepWin.close() }

            #expect(action("accessibilityPerformPress", on: try await waitFor("workflow-model-open", window: stepWin, enabled: true)))
            // Initially invalid because `high` is unsupported when `efforts == []`.
            _ = try await waitFor("workflow-model-apply", window: stepWin, enabled: false)
            let stepEffortPicker = try await waitFor("workflow-step-effort", window: stepWin, enabled: true)
            #expect(allTexts(in: stepWin).contains("Unavailable · high"))

            // Clearing to "Use native setting" (`nil`) re-enables Apply and submits `effort == nil`.
            try await selectMenuOption("Use native setting", on: stepEffortPicker)
            let stepApplyBtn = try await waitFor("workflow-model-apply", window: stepWin, enabled: true)
            #expect(action("accessibilityPerformPress", on: stepApplyBtn))
            for _ in 0..<100 where stepSelection?.effort != nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(stepSelection == .init(model: "M", effort: nil))

            // --- Part 3 (Preserved): When model has empty efforts AND effort is nil, Effort Picker stays hidden ---
            var cleanLoaded = false
            let cleanEndpoint = AgentWorkflowEndpoint(id: "r03-r4-clean-empty-efforts", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case let .launchCatalog(pluginID, _, _, _) = request.operation {
                    if pluginID != nil { cleanLoaded = true }
                    response.launchCatalog = .init(engines: engines, sessions: [], models: pluginID == nil ? nil : boundNoEfforts)
                }
                return response
            }
            let cleanHost = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: cleanEndpoint,
                    hostID: hostID,
                    role: .init(agentInstanceID: UUID(), name: "Reviewer"),
                    initial: .init(
                        pluginID: "claude-code",
                        modelSelection: .init(model: "M", effort: nil),
                        destination: .newRoom,
                        workingDirectory: "/work/bound"
                    )
                ) { _ in }
            })
            let cleanWin = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            cleanWin.isReleasedWhenClosed = false
            cleanWin.contentView = cleanHost
            cleanWin.orderBack(nil)
            defer { cleanWin.close() }

            for _ in 0..<100 where !cleanLoaded {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(80))
            let hasEffortPicker = element("workflow-autocreate-effort", in: cleanWin) != nil
                || cleanWin.sheets.contains(where: { element("workflow-autocreate-effort", in: $0) != nil })
            #expect(!hasEffortPicker)
        }

        @Test("Cross-Host remote Auto-create & bound step models display Host B models, fence rapid A->B->A late responses, and fail closed without Host A fallback")
        func crossHostRemoteModelsIsolateHostBFenceLateResponsesAndNeverFallBackToHostA() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let projectID = UUID()
            let hostA = UUID()
            let hostB = UUID()
            let hostOld = UUID()
            let hostMissing = UUID()

            let engineA = AgentWorkflowLaunchCatalog.Engine(
                id: "codex",
                name: "Codex",
                providers: [.init(id: "openai-a", name: "Account A")],
                defaultProviderID: nil,
                supportsLaunchModelSelection: true
            )
            let engineB = AgentWorkflowLaunchCatalog.Engine(
                id: "codex",
                name: "Codex",
                providers: [.init(id: "openai-b", name: "Account B")],
                defaultProviderID: nil,
                supportsLaunchModelSelection: true
            )
            let modelsA: [AgentModelOption] = [
                .init(id: "gpt-a-only", name: "Model A Only", efforts: ["low"], defaultEffort: "low"),
            ]
            let modelsB: [AgentModelOption] = [
                .init(id: "gpt-b-pro", name: "Model B Pro", efforts: ["medium", "xhigh"], defaultEffort: "xhigh"),
            ]

            // --- Part 1a: Rapid A -> B switch fences a suspended late Host A response so it never pollutes Host B's models ---
            var part1aHostAEntered = false
            var part1aResumeHostA: CheckedContinuation<Void, Never>?
            var part1aHostBQueries = 0
            var part1aHostBObservedDir: String?
            let endpointAB = AgentWorkflowEndpoint(id: "cross-host-ui-a-to-b", name: "Mac A", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostA)
                switch request.operation {
                case let .launchCatalog(pluginID, _, _, _):
                    if pluginID != nil {
                        part1aHostAEntered = true
                        await withCheckedContinuation { continuation in
                            part1aResumeHostA = continuation
                        }
                    }
                    response.launchCatalog = .init(
                        engines: [engineA],
                        sessions: [],
                        models: pluginID == nil ? nil : modelsA
                    )
                case let .remoteLaunchModelCatalog(reqProjectID, targetHostID, pluginID, _, _, workingDirectory):
                    #expect(reqProjectID == projectID)
                    #expect(targetHostID == hostB)
                    #expect(pluginID == "codex")
                    part1aHostBQueries += 1
                    part1aHostBObservedDir = workingDirectory
                    response.launchCatalog = .init(engines: [engineB], sessions: [], models: modelsB)
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }

            let catalogB = AgentWorkflowLaunchCatalog(engines: [engineB], sessions: [])
            let statusB = AgentWorkflowProjectCatalog.HostStatus(
                hostID: hostB,
                hostName: "Mac B",
                isConnected: true,
                isAuthorized: true,
                launchCatalog: catalogB,
                supportsRemoteModels: true
            )
            let statusOld = AgentWorkflowProjectCatalog.HostStatus(
                hostID: hostOld,
                hostName: "Old Mac",
                isConnected: true,
                isAuthorized: true,
                launchCatalog: catalogB,
                supportsRemoteModels: false
            )
            let statusMissing = AgentWorkflowProjectCatalog.HostStatus(
                hostID: hostMissing,
                hostName: "Missing Mac",
                isConnected: true,
                isAuthorized: false,
                issue: "Delegation authorization is required on Missing Mac.",
                launchCatalog: nil,
                supportsRemoteModels: false
            )

            let winAB = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            winAB.isReleasedWhenClosed = false
            winAB.contentView = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: endpointAB,
                    hostID: hostA,
                    role: .init(agentInstanceID: UUID(), name: "Remote Reviewer"),
                    initial: .init(
                        pluginID: "codex",
                        modelSelection: .init(model: "gpt-b-pro", effort: "xhigh"),
                        destination: .newRoom,
                        workingDirectory: "/work/shared",
                        hostID: hostA
                    ),
                    workflowWorkingDirectory: "/work/shared",
                    projectID: projectID,
                    availableHosts: [
                        (hostA, "Mac A"),
                        (hostB, "Mac B"),
                        (hostOld, "Old Mac"),
                        (hostMissing, "Missing Mac"),
                    ],
                    launchCatalogsByHostID: [hostB: catalogB, hostOld: catalogB],
                    hostStatusesByID: [hostB: statusB, hostOld: statusOld, hostMissing: statusMissing]
                ) { _ in }
            })
            winAB.orderBack(nil)
            defer { winAB.close() }

            for _ in 0..<100 where winAB.sheets.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            winAB.sheets.first?.setContentSize(.init(width: 540, height: 920))
            for _ in 0..<100 where !part1aHostAEntered {
                try await Task.sleep(for: .milliseconds(20))
            }
            // Switch from Mac A -> Mac B while Host A's model query is still in-flight!
            let hostPickerAB = try await waitFor("workflow-autocreate-host", window: winAB, enabled: true)
            try await selectMenuOption("Mac B", on: hostPickerAB)
            for _ in 0..<100 where !allTexts(in: winAB).contains("Model B Pro") {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(part1aHostBQueries == 1)
            #expect(part1aHostBObservedDir == "/work/shared")
            // Release late Host A response -> must NEVER pollute Host B's displayed model!
            part1aResumeHostA?.resume()
            part1aResumeHostA = nil
            try await Task.sleep(for: .milliseconds(80))
            let afterLateATexts = allTexts(in: winAB)
            #expect(afterLateATexts.contains("Model B Pro"))
            #expect(!afterLateATexts.contains("Model A Only"))

            // --- Part 1b: Rapid B -> A switch fences a suspended late Host B response so it never pollutes Host A's models ---
            var hostALaunchQueries = 0
            var hostAModelQueries = 0
            var hostBEntered = false
            var resumeHostB: CheckedContinuation<Void, Never>?

            let switchEndpoint = AgentWorkflowEndpoint(id: "cross-host-ui-b-to-a", name: "Mac A", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostA)
                switch request.operation {
                case let .launchCatalog(pluginID, _, _, _):
                    hostALaunchQueries += 1
                    if pluginID != nil {
                        hostAModelQueries += 1
                    }
                    response.launchCatalog = .init(
                        engines: [engineA],
                        sessions: [],
                        models: pluginID == nil ? nil : modelsA
                    )
                case let .remoteLaunchModelCatalog(reqProjectID, targetHostID, pluginID, _, _, _):
                    #expect(reqProjectID == projectID)
                    #expect(targetHostID == hostB)
                    #expect(pluginID == "codex")
                    hostBEntered = true
                    await withCheckedContinuation { continuation in
                        resumeHostB = continuation
                    }
                    response.launchCatalog = .init(engines: [engineB], sessions: [], models: modelsB)
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }

            let hostView = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: switchEndpoint,
                    hostID: hostA,
                    role: .init(agentInstanceID: UUID(), name: "Remote Reviewer"),
                    initial: .init(
                        pluginID: "codex",
                        modelSelection: .init(model: "gpt-b-pro", effort: "xhigh"),
                        destination: .newRoom,
                        workingDirectory: "/work/shared",
                        hostID: hostB
                    ),
                    workflowWorkingDirectory: "/work/shared",
                    projectID: projectID,
                    availableHosts: [
                        (hostA, "Mac A"),
                        (hostB, "Mac B"),
                        (hostOld, "Old Mac"),
                        (hostMissing, "Missing Mac"),
                    ],
                    launchCatalogsByHostID: [hostB: catalogB, hostOld: catalogB],
                    hostStatusesByID: [hostB: statusB, hostOld: statusOld, hostMissing: statusMissing]
                ) { _ in }
            })
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hostView
            window.orderBack(nil)
            defer { window.close() }

            for _ in 0..<100 where window.sheets.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            window.sheets.first?.setContentSize(.init(width: 540, height: 920))
            for _ in 0..<100 where !hostBEntered {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(hostALaunchQueries == 0)
            // Switch back to Mac A while Host B's remote request is still suspended!
            let hostPicker = try await waitFor("workflow-autocreate-host", window: window, enabled: true)
            try await selectMenuOption("Mac A", on: hostPicker)
            for _ in 0..<100 where hostAModelQueries < 1 {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(60))
            // Now release the late Host B response -> must NEVER pollute Host A's models!
            resumeHostB?.resume()
            resumeHostB = nil
            try await Task.sleep(for: .milliseconds(80))
            let afterLateBTexts = allTexts(in: window)
            #expect(afterLateBTexts.contains("Configured · gpt-b-pro"))
            #expect(!afterLateBTexts.contains("Model B Pro"))

            // --- Part 2: Missing remote base catalog NEVER falls back to Host A's engines/rooms & preserves saved model/effort ---
            var missingHostAQueries = 0
            let missingEndpoint = AgentWorkflowEndpoint(id: "missing-remote-cat", name: "Mac A", connected: { true }, supported: { true }) { _ in
                missingHostAQueries += 1
                throw AgentWorkflowError("Coordinator A must not be queried when remote Host catalog is missing")
            }
            let missingWin = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            missingWin.isReleasedWhenClosed = false
            missingWin.contentView = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: missingEndpoint,
                    hostID: hostA,
                    role: .init(agentInstanceID: UUID(), name: "Missing Role"),
                    initial: .init(
                        pluginID: "codex",
                        modelSelection: .init(model: "saved-model", effort: "high"),
                        destination: .newRoom,
                        workingDirectory: "/work/shared",
                        hostID: hostMissing
                    ),
                    projectID: projectID,
                    availableHosts: [(hostA, "Mac A"), (hostMissing, "Missing Mac")],
                    launchCatalogsByHostID: [:],
                    hostStatusesByID: [hostMissing: statusMissing]
                ) { _ in }
            })
            missingWin.orderBack(nil)
            defer { missingWin.close() }
            try await Task.sleep(for: .milliseconds(120))
            #expect(missingHostAQueries == 0)
            let missingTexts = allTexts(in: missingWin)
            #expect(missingTexts.contains { $0.contains("Delegation authorization is required on Missing Mac") })
            #expect(element("workflow-autocreate-preserved-effort", in: missingWin) != nil
                || missingWin.sheets.contains(where: { element("workflow-autocreate-preserved-effort", in: $0) != nil }))

            // --- Part 3: Old Participant Host (`supportsRemoteModels == false`) fails closed on step model sheet & preserves saved selection ---
            var oldHostQueries = 0
            let oldStepEndpoint = AgentWorkflowEndpoint(id: "old-remote-step", name: "Mac A", connected: { true }, supported: { true }) { _ in
                oldHostQueries += 1
                throw AgentWorkflowError("Must not query Host A for unsupported remote Host")
            }
            let savedStepOverride = AgentModelSelection(model: "saved-remote-model", effort: "high")
            var boundStepSelection: AgentModelSelection? = savedStepOverride
            let remoteInstanceOld = AgentWorkflowInstance(
                hostID: hostOld,
                pluginID: "codex",
                processID: 55,
                processRuntimeID: "rt-old",
                workspacePane: .init(serverID: "srv-old", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%5",
                conversationID: "conv-old",
                displayName: "Old Agent",
                workingDirectory: "/work/shared",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            let oldStepWin = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: .titled, backing: .buffered, defer: false)
            oldStepWin.isReleasedWhenClosed = false
            oldStepWin.contentView = NSHostingView(rootView: AgentWorkflowModelSettings(
                endpoint: oldStepEndpoint,
                hostID: hostA,
                projectID: projectID,
                instance: remoteInstanceOld,
                remoteHostStatus: statusOld,
                selection: Binding(get: { boundStepSelection }, set: { boundStepSelection = $0 })
            ).padding())
            oldStepWin.orderBack(nil)
            defer { oldStepWin.close() }

            #expect(action("accessibilityPerformPress", on: try await waitFor("workflow-model-open", window: oldStepWin, enabled: true)))
            _ = try await waitFor("workflow-step-preserved-selection", window: oldStepWin)
            try await Task.sleep(for: .milliseconds(80))
            #expect(oldHostQueries == 0)
            #expect(boundStepSelection == savedStepOverride)
            let oldTexts = allTexts(in: oldStepWin)
            #expect(oldTexts.contains { $0.contains("Update CtrlX on Old Mac") })
        }

        @Test("Round 1 Review (#2/#3/#4/#5): Host switch keeps Auto provider without leaking Host A default, same-process conversation switch rejects stale snapshot, same-scope refresh failure disables Apply while preserving draft, and missing status emits zero RPCs")
        func round1ReviewFixesProviderAutoHostSwitchConversationDriftRefreshFailureAndCapabilityGate() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let projectID = UUID()
            let hostA = UUID()
            let hostB = UUID()

            // --- #2: New role on A (defaultProviderID = "openai:c1") switched to B (dir bound to "openai:c2") keeps providerID == nil ---
            let engineA = AgentWorkflowLaunchCatalog.Engine(
                id: "codex",
                name: "Codex",
                providers: [.init(id: "openai:c1", name: "Account C1")],
                defaultProviderID: "openai:c1",
                supportsLaunchModelSelection: true
            )
            let engineB = AgentWorkflowLaunchCatalog.Engine(
                id: "codex",
                name: "Codex",
                providers: [.init(id: "openai:c2", name: "Account C2")],
                defaultProviderID: "openai:c2",
                supportsLaunchModelSelection: true
            )
            let modelsA: [AgentModelOption] = [.init(id: "model-a-c1", name: "Model A C1", efforts: ["low"], defaultEffort: "low")]
            let modelsBDir: [AgentModelOption] = [.init(id: "model-b-c2", name: "Model B Dir C2", efforts: ["high"], defaultEffort: "high")]
            let catalogB = AgentWorkflowLaunchCatalog(engines: [engineB], sessions: [])
            let statusB = AgentWorkflowProjectCatalog.HostStatus(
                hostID: hostB,
                hostName: "Mac B",
                isConnected: true,
                isAuthorized: true,
                launchCatalog: catalogB,
                supportsRemoteModels: true
            )

            var observedAProviderIDs: [String?] = []
            var observedBProviderIDs: [String?] = []
            var observedBDirs: [String?] = []
            var savedNewRoleSpec: AgentWorkflowAgentLaunchSpec?
            let endpointNewRole = AgentWorkflowEndpoint(id: "r1-provider-auto", name: "Mac A", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostA)
                switch request.operation {
                case let .launchCatalog(pluginID, providerID, _, _):
                    if pluginID != nil {
                        observedAProviderIDs.append(providerID)
                    }
                    response.launchCatalog = .init(engines: [engineA], sessions: [], models: pluginID == nil ? nil : modelsA)
                case let .remoteLaunchModelCatalog(_, targetHostID, _, providerID, _, dir):
                    #expect(targetHostID == hostB)
                    observedBProviderIDs.append(providerID)
                    observedBDirs.append(dir)
                    response.launchCatalog = .init(
                        engines: [engineB],
                        sessions: [],
                        models: providerID == nil ? modelsBDir : []
                    )
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }
            let win2 = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            win2.isReleasedWhenClosed = false
            win2.contentView = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: endpointNewRole,
                    hostID: hostA,
                    role: .init(agentInstanceID: UUID(), name: "Reviewer"),
                    initial: nil,
                    workflowWorkingDirectory: "/work/shared",
                    projectID: projectID,
                    availableHosts: [(hostA, "Mac A"), (hostB, "Mac B")],
                    launchCatalogsByHostID: [hostB: catalogB],
                    hostStatusesByID: [hostB: statusB]
                ) { savedNewRoleSpec = $0 }
            })
            win2.orderBack(nil)
            defer { win2.close() }

            for _ in 0..<100 where win2.sheets.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            win2.sheets.first?.setContentSize(.init(width: 540, height: 920))
            for _ in 0..<100 where observedAProviderIDs.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!observedAProviderIDs.isEmpty && observedAProviderIDs.allSatisfy { $0 == nil })

            let hostPicker2 = try await waitFor("workflow-autocreate-host", window: win2, enabled: true)
            try await selectMenuOption("Mac B", on: hostPicker2)
            for _ in 0..<100 where observedBProviderIDs.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!observedBProviderIDs.isEmpty && observedBProviderIDs.allSatisfy { $0 == nil })
            #expect(!observedBDirs.isEmpty && observedBDirs.allSatisfy { $0 == "/work/shared" })
            let saveBtn2 = try await waitFor("workflow-autocreate-save", window: win2, enabled: true)
            #expect(action("accessibilityPerformPress", on: saveBtn2))
            for _ in 0..<100 where savedNewRoleSpec == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(savedNewRoleSpec?.hostID == hostB)
            #expect(savedNewRoleSpec?.providerID == nil)

            // Also verify switching Host on an existing spec with explicit Host A provider clears Host A's providerID,
            // while saving on Host A without switching preserves the explicit saved providerID.
            var savedExplicitPreserved: AgentWorkflowAgentLaunchSpec?
            let win2Preserve = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            win2Preserve.isReleasedWhenClosed = false
            win2Preserve.contentView = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: endpointNewRole,
                    hostID: hostA,
                    role: .init(agentInstanceID: UUID(), name: "Local Reviewer"),
                    initial: .init(
                        pluginID: "codex",
                        providerID: "openai:c1",
                        destination: .newRoom,
                        workingDirectory: "/work/shared",
                        hostID: hostA
                    ),
                    workflowWorkingDirectory: "/work/shared",
                    projectID: projectID,
                    availableHosts: [(hostA, "Mac A"), (hostB, "Mac B")],
                    launchCatalogsByHostID: [hostB: catalogB],
                    hostStatusesByID: [hostB: statusB]
                ) { savedExplicitPreserved = $0 }
            })
            win2Preserve.orderBack(nil)
            defer { win2Preserve.close() }
            let saveBtnPreserve = try await waitFor("workflow-autocreate-save", window: win2Preserve, enabled: true)
            #expect(action("accessibilityPerformPress", on: saveBtnPreserve))
            for _ in 0..<100 where savedExplicitPreserved == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(savedExplicitPreserved?.providerID == "openai:c1")

            var switchedExplicitQueryProviders: [String?] = []
            var savedSwitchedExplicit: AgentWorkflowAgentLaunchSpec?
            let endpointSwitchExplicit = AgentWorkflowEndpoint(id: "r1-provider-clear", name: "Mac A", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostA)
                switch request.operation {
                case let .launchCatalog(pluginID, _, _, _):
                    response.launchCatalog = .init(engines: [engineA], sessions: [], models: pluginID == nil ? nil : modelsA)
                case let .remoteLaunchModelCatalog(_, _, _, providerID, _, _):
                    switchedExplicitQueryProviders.append(providerID)
                    response.launchCatalog = .init(engines: [engineB], sessions: [], models: modelsBDir)
                default:
                    throw AgentWorkflowError("Unexpected operation")
                }
                return response
            }
            let win2Switch = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            win2Switch.isReleasedWhenClosed = false
            win2Switch.contentView = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: endpointSwitchExplicit,
                    hostID: hostA,
                    role: .init(agentInstanceID: UUID(), name: "Moved Reviewer"),
                    initial: .init(
                        pluginID: "codex",
                        providerID: "openai:c1",
                        destination: .newRoom,
                        workingDirectory: "/work/shared",
                        hostID: hostA
                    ),
                    workflowWorkingDirectory: "/work/shared",
                    projectID: projectID,
                    availableHosts: [(hostA, "Mac A"), (hostB, "Mac B")],
                    launchCatalogsByHostID: [hostB: catalogB],
                    hostStatusesByID: [hostB: statusB]
                ) { savedSwitchedExplicit = $0 }
            })
            win2Switch.orderBack(nil)
            defer { win2Switch.close() }
            for _ in 0..<100 where win2Switch.sheets.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            win2Switch.sheets.first?.setContentSize(.init(width: 540, height: 920))
            let hostPicker2Switch = try await waitFor("workflow-autocreate-host", window: win2Switch, enabled: true)
            try await selectMenuOption("Mac B", on: hostPicker2Switch)
            for _ in 0..<100 where switchedExplicitQueryProviders.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!switchedExplicitQueryProviders.isEmpty && switchedExplicitQueryProviders.allSatisfy { $0 == nil })
            let saveBtnSwitch = try await waitFor("workflow-autocreate-save", window: win2Switch, enabled: true)
            #expect(action("accessibilityPerformPress", on: saveBtnSwitch))
            for _ in 0..<100 where savedSwitchedExplicit == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(savedSwitchedExplicit?.hostID == hostB)
            #expect(savedSwitchedExplicit?.providerID == nil)

            // --- #3: Same-process conversation switch (same runtimeID, conv-X -> conv-Y) is rejected in step model sheet ---
            let remoteInstConvX = AgentWorkflowInstance(
                hostID: hostB,
                pluginID: "codex",
                processID: 88,
                processRuntimeID: "rt-same",
                workspacePane: .init(serverID: "srv-b", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%8",
                conversationID: "conv-X",
                displayName: "Agent B",
                workingDirectory: "/work/shared",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            var sentExpectedConversation: String?
            var convSelection: AgentModelSelection? = .init(model: "saved-x", effort: "high")
            let convEndpoint = AgentWorkflowEndpoint(id: "r1-conv-drift", name: "Mac A", connected: { true }, supported: { true }) { request in
                guard case let .remoteInstanceModels(_, _, _, _, expectedConv) = request.operation else {
                    throw AgentWorkflowError("Unexpected operation")
                }
                sentExpectedConversation = expectedConv
                var response = AgentWorkflowResponse(hostID: hostA)
                response.modelSnapshot = .init(
                    runtimeID: "rt-same",
                    models: modelsBDir,
                    selection: .init(model: "model-b-c2", effort: "high"),
                    unavailableReason: nil,
                    conversationID: "conv-Y"
                )
                return response
            }
            let win3 = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: .titled, backing: .buffered, defer: false)
            win3.isReleasedWhenClosed = false
            win3.contentView = NSHostingView(rootView: AgentWorkflowModelSettings(
                endpoint: convEndpoint,
                hostID: hostA,
                projectID: projectID,
                instance: remoteInstConvX,
                remoteHostStatus: statusB,
                selection: Binding(get: { convSelection }, set: { convSelection = $0 })
            ).padding())
            win3.orderBack(nil)
            defer { win3.close() }
            #expect(action("accessibilityPerformPress", on: try await waitFor("workflow-model-open", window: win3, enabled: true)))
            for _ in 0..<100 where sentExpectedConversation == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(sentExpectedConversation == "conv-X")
            _ = try await waitFor("workflow-step-preserved-selection", window: win3)
            _ = try await waitFor("workflow-model-apply", window: win3, enabled: false)
            #expect(allTexts(in: win3).contains { $0.contains("The Agent changed") })

            // --- #4a: Same-scope `Refresh models` failure on bound step model disables Apply & preserves saved selection ---
            var failNextRefresh = false
            var refreshCalls = 0
            var refreshSelection: AgentModelSelection? = .init(model: "model-b-c2", effort: "high")
            let refreshStepEndpoint = AgentWorkflowEndpoint(id: "r1-refresh-fail-step", name: "Mac A", connected: { true }, supported: { true }) { request in
                guard case .remoteInstanceModels = request.operation else {
                    throw AgentWorkflowError("Unexpected operation")
                }
                refreshCalls += 1
                if failNextRefresh {
                    throw AgentWorkflowError("Host B went offline")
                }
                var response = AgentWorkflowResponse(hostID: hostA)
                response.modelSnapshot = .init(
                    runtimeID: "rt-same",
                    models: modelsBDir,
                    selection: .init(model: "model-b-c2", effort: "high"),
                    unavailableReason: nil,
                    conversationID: "conv-X"
                )
                return response
            }
            let win4a = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: .titled, backing: .buffered, defer: false)
            win4a.isReleasedWhenClosed = false
            win4a.contentView = NSHostingView(rootView: AgentWorkflowModelSettings(
                endpoint: refreshStepEndpoint,
                hostID: hostA,
                projectID: projectID,
                instance: remoteInstConvX,
                remoteHostStatus: statusB,
                selection: Binding(get: { refreshSelection }, set: { refreshSelection = $0 })
            ).padding())
            win4a.orderBack(nil)
            defer { win4a.close() }
            #expect(action("accessibilityPerformPress", on: try await waitFor("workflow-model-open", window: win4a, enabled: true)))
            _ = try await waitFor("workflow-model-apply", window: win4a, enabled: true)
            #expect(refreshCalls == 1)

            failNextRefresh = true
            let stepRefreshBtn = try await waitFor("workflow-step-refresh-models", window: win4a, enabled: true)
            #expect(action("accessibilityPerformPress", on: stepRefreshBtn))
            for _ in 0..<100 where refreshCalls < 2 {
                try await Task.sleep(for: .milliseconds(20))
            }
            _ = try await waitFor("workflow-model-apply", window: win4a, enabled: false)
            _ = try await waitFor("workflow-step-preserved-selection", window: win4a)
            #expect(allTexts(in: win4a).contains { $0.contains("Host B went offline") })
            #expect(refreshSelection == .init(model: "model-b-c2", effort: "high"))

            // --- #4b (Sibling): Same-scope `Refresh models` failure on Auto-create clears stale models & preserves effort ---
            var failAutoRefresh = false
            var autoRefreshCalls = 0
            let autoRefreshEndpoint = AgentWorkflowEndpoint(id: "r1-refresh-fail-auto", name: "Mac A", connected: { true }, supported: { true }) { request in
                guard case .remoteLaunchModelCatalog = request.operation else {
                    throw AgentWorkflowError("Unexpected operation")
                }
                autoRefreshCalls += 1
                if failAutoRefresh {
                    throw AgentWorkflowError("Delegation revoked during refresh")
                }
                var response = AgentWorkflowResponse(hostID: hostA)
                response.launchCatalog = .init(engines: [engineB], sessions: [], models: modelsBDir)
                return response
            }
            let win4b = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            win4b.isReleasedWhenClosed = false
            win4b.contentView = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: autoRefreshEndpoint,
                    hostID: hostA,
                    role: .init(agentInstanceID: UUID(), name: "Remote Reviewer"),
                    initial: .init(
                        pluginID: "codex",
                        modelSelection: .init(model: "model-b-c2", effort: "high"),
                        destination: .newRoom,
                        workingDirectory: "/work/shared",
                        hostID: hostB
                    ),
                    projectID: projectID,
                    availableHosts: [(hostA, "Mac A"), (hostB, "Mac B")],
                    launchCatalogsByHostID: [hostB: catalogB],
                    hostStatusesByID: [hostB: statusB]
                ) { _ in }
            })
            win4b.orderBack(nil)
            defer { win4b.close() }
            for _ in 0..<100 where !allTexts(in: win4b).contains("Model B Dir C2") {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(autoRefreshCalls == 1)

            failAutoRefresh = true
            let autoRefreshBtn = try await waitFor("workflow-autocreate-refresh-models", window: win4b, enabled: true)
            #expect(action("accessibilityPerformPress", on: autoRefreshBtn))
            for _ in 0..<100 where autoRefreshCalls < 2 {
                try await Task.sleep(for: .milliseconds(20))
            }
            for _ in 0..<100 where allTexts(in: win4b).contains("Model B Dir C2") {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!allTexts(in: win4b).contains("Model B Dir C2"))
            #expect(element("workflow-autocreate-preserved-effort", in: win4b) != nil
                || win4b.sheets.contains(where: { element("workflow-autocreate-preserved-effort", in: $0) != nil }))

            // --- #5: Missing `remoteHostStatus` / `hostStatusesByID` & endpoint lacking `supportsRemoteModels` emit ZERO RPCs ---
            var missingStatusRPCs = 0
            let zeroRPCEndpoint = AgentWorkflowEndpoint(id: "r1-zero-rpc", name: "Mac A", connected: { true }, supported: { true }) { _ in
                missingStatusRPCs += 1
                throw AgentWorkflowError("Must not send RPC when remote Host status is missing")
            }
            var missingStepSelection: AgentModelSelection? = .init(model: "saved-b", effort: "high")
            let win5a = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: .titled, backing: .buffered, defer: false)
            win5a.isReleasedWhenClosed = false
            win5a.contentView = NSHostingView(rootView: AgentWorkflowModelSettings(
                endpoint: zeroRPCEndpoint,
                hostID: hostA,
                projectID: projectID,
                instance: remoteInstConvX,
                remoteHostStatus: nil,
                selection: Binding(get: { missingStepSelection }, set: { missingStepSelection = $0 })
            ).padding())
            win5a.orderBack(nil)
            defer { win5a.close() }
            #expect(action("accessibilityPerformPress", on: try await waitFor("workflow-model-open", window: win5a, enabled: true)))
            _ = try await waitFor("workflow-step-preserved-selection", window: win5a)
            _ = try await waitFor("workflow-model-apply", window: win5a, enabled: false)
            try await Task.sleep(for: .milliseconds(80))
            #expect(missingStatusRPCs == 0)

            let win5b = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 520, height: 560), styleMask: .titled, backing: .buffered, defer: false)
            win5b.isReleasedWhenClosed = false
            win5b.contentView = NSHostingView(rootView: Color.clear.frame(width: 520, height: 560).sheet(isPresented: .constant(true)) {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: zeroRPCEndpoint,
                    hostID: hostA,
                    role: .init(agentInstanceID: UUID(), name: "No Status Role"),
                    initial: .init(
                        pluginID: "codex",
                        modelSelection: .init(model: "saved-b", effort: "high"),
                        destination: .newRoom,
                        workingDirectory: "/work/shared",
                        hostID: hostB
                    ),
                    projectID: projectID,
                    availableHosts: [(hostA, "Mac A"), (hostB, "Mac B")],
                    launchCatalogsByHostID: [hostB: catalogB],
                    hostStatusesByID: [:]
                ) { _ in }
            })
            win5b.orderBack(nil)
            defer { win5b.close() }
            try await Task.sleep(for: .milliseconds(120))
            #expect(missingStatusRPCs == 0)
            #expect(element("workflow-autocreate-preserved-effort", in: win5b) != nil
                || win5b.sheets.contains(where: { element("workflow-autocreate-preserved-effort", in: $0) != nil }))

            var oldEndpointRPCs = 0
            let oldCoordinatorEndpoint = AgentWorkflowEndpoint(
                id: "r1-old-coord",
                name: "Old Coord",
                connected: { true },
                supported: { true },
                supportsRemoteModels: { false }
            ) { _ in
                oldEndpointRPCs += 1
                return AgentWorkflowResponse(hostID: hostA)
            }
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await oldCoordinatorEndpoint.request(
                    .remoteLaunchModelCatalog(projectID: projectID, targetHostID: hostB, pluginID: "codex", providerID: nil, refresh: false),
                    hostID: hostA
                )
            }
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await oldCoordinatorEndpoint.request(
                    .remoteInstanceModels(projectID: projectID, targetHostID: hostB, instanceID: remoteInstConvX.id, refresh: false, expectedConversationID: "conv-X"),
                    hostID: hostA
                )
            }
            #expect(oldEndpointRPCs == 0)
        }
    }
#endif

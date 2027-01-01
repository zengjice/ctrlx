#if os(macOS)
    import AppKit
    import Clocks
    import CtrlxLoopbackTestSupport
    import CtrlxNetworking
    import Dependencies
    import SwiftUI
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor
    @Suite(.serialized)
    struct AgentWorkflowEditorUITests {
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

        private func textField(_ id: String, in root: Any) -> NSTextField? {
            AgentWorkflowUITestHelpers.textField(id, in: root)
        }

        private func setTextField(_ id: String, to value: String, in window: NSWindow) async throws {
            try await wait("Missing text field: \(id)") { textField(id, in: window) != nil }
            let field = try #require(textField(id, in: window))
            field.stringValue = value
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            try await Task.sleep(for: .milliseconds(50))
        }

        private func showsAgent(_ agent: AgentWorkflowInstance, in window: NSWindow) -> Bool {
            let text = "\(agent.displayName) · \(agent.readiness.title)"
            return ["accessibilityLabel", "accessibilityValue"].contains {
                element(text, in: window, attributeName: $0) != nil
            }
        }

        private func wait(_ message: String = "Workflow editor did not reach the expected UI state", _ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(condition(), "\(message)")
        }

        private func click(_ id: String, in window: NSWindow, attributeName: String = "accessibilityIdentifier") async throws {
            try await wait("Missing control: \(id)") { element(id, in: window, attributeName: attributeName) != nil }
            let object = try #require(element(id, in: window, attributeName: attributeName))
            try #require(object.responds(to: NSSelectorFromString("accessibilityPerformPress")), "Cannot press \(id)")
            _ = press(object)
            try await Task.sleep(for: .milliseconds(50))
        }

        private func addExistingAgent(_ instance: AgentWorkflowInstance, in window: NSWindow) async throws {
            try await click("workflow-add-role", in: window)
            try await click("Add existing Agent", in: window, attributeName: "accessibilityLabel")
            let id = "workflow-choose-agent-\(instance.id)"
            try await wait { element(id, in: window) != nil }
            let button = try #require(element(id, in: window))
            let label = try #require(attribute("accessibilityLabel", from: button) as? String)
            #expect(label.contains(instance.displayName))
            #expect(label.contains(instance.workingDirectory))
            #expect(label.contains(instance.paneID))
            try await click(id, in: window)
            try await wait { window.sheets.isEmpty }
        }

        private func inputs(in view: NSView) -> [AgentWorkflowTextInput.TextView] {
            guard !view.isHiddenOrHasHiddenAncestor else { return [] }
            if let text = view as? AgentWorkflowTextInput.TextView {
                return [text]
            }
            return view.subviews.flatMap { inputs(in: $0) }
        }

        private func capture(_ view: NSView, name: String) throws {
            guard let directory = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_UI_EVIDENCE"] else { return }
            view.layoutSubtreeIfNeeded()
            view.window?.displayIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
        }

        @Test(arguments: ["light", "dark", "large-type"])
        func workflowMapRendersLoopAndRuntimeStatus(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            var definition = AgentWorkflowDefinition(name: "Develop and review", hostID: UUID(), nodes: [], edges: [], entryNodeID: UUID())
            TestReviewLoopDefinition.apply(to: &definition, developerID: UUID(), reviewerID: UUID())
            var run = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            for (index, node) in definition.nodes.prefix(3).enumerated() {
                let id = UUID()
                let delivery = AgentWorkflowDelivery(runID: run.id, round: 1, invocationID: id, toAgentID: node.agentInstanceID, sources: [], input: .init())
                var invocation = AgentWorkflowInvocation(id: id, nodeID: node.id, round: 1, delivery: delivery, createdAt: Date())
                invocation.status = index < 2 ? .succeeded : .running
                run.invocations.append(invocation)
            }
            let state = AgentWorkflowRunState(run, currentInstances: [])
            let hosting = NSHostingView(rootView: VStack(alignment: .leading, spacing: 14) {
                Text("Develop, review and repair").font(.title3.bold())
                Text("Round 1 · Review is running").font(.subheadline).foregroundStyle(.secondary)
                AgentWorkflowDiagram(definition: definition, state: state)
            }
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.background)
            .environment(\.colorScheme, mode == "dark" ? .dark : .light)
            .environment(\.dynamicTypeSize, mode == "large-type" ? .accessibility2 : .large))
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 1_460, height: mode == "large-type" ? 600 : 310), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            try await wait { element("workflow-diagram-step-\(definition.nodes[0].id)", in: window) != nil }
            #expect(element("workflow-diagram", in: window) != nil)
            try capture(hosting, name: "workflow-map-\(mode)")
        }

        @Test
        func duplicatedBuiltInPresetRequiresNamePreservesScenarioAndStartsOnlySavedRevision() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let builtIn = try AgentWorkflowScenario.bugfix.builtInDefinition(hostID: hostID)
            var draft = builtIn.duplicated(applying: .init(commit: true))
            draft.name = ""
            var saved: AgentWorkflowDefinition?
            var start: AgentWorkflowDefinitionSummary?
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .attachments: response.attachments = []
                case let .save(definition, expectedRevision, _):
                    #expect(expectedRevision == nil && saved == nil)
                    saved = definition
                    saved?.revision = 7
                    response.definition = saved
                default: Issue.record("Preview must not start a run or write any other state")
                }
                return response
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 800, height: 1_400), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowEditor(endpoint: endpoint, definition: draft, isNew: true, createAgent: nil, onStart: { start = $0 }))
            window.orderBack(nil)
            defer { window.close() }
            try await wait("Required name hint must show when workflow name is empty") {
                element("workflow-name-required-hint", in: window) != nil
            }
            #expect(element("workflow-scenarios", in: window) == nil)
            let nameField = try #require(textField("workflow-name-field", in: window))
            #expect(nameField.stringValue.isEmpty)
            let saveButton = try #require(element("workflow-editor-save", in: window))
            let saveAndRunButton = try #require(element("workflow-save-and-run", in: window))
            #expect(!isEnabled(saveButton) && !isEnabled(saveAndRunButton))

            try await setTextField("workflow-name-field", to: "   ", in: window)
            #expect(!isEnabled(saveButton) && !isEnabled(saveAndRunButton))

            try await setTextField("workflow-name-field", to: "  Bugfix rollout  ", in: window)
            try await wait("Save and run unlocks once a non-empty name is entered") {
                element("workflow-name-required-hint", in: window) == nil
                    && element("workflow-save-and-run", in: window).map(isEnabled) == true
            }
            try await click("workflow-save-and-run", in: window)
            try await wait { start != nil }
            let definition = try #require(saved)
            #expect(definition.isBuiltIn == nil)
            #expect(definition.name == "Bugfix rollout" && definition.loop?.maximumRounds == 20)
            #expect(definition.nodes.last?.name == "Commit")
            #expect(definition.template?.scenarioID == AgentWorkflowScenario.bugfix.id)
            #expect(definition.tags == [AgentWorkflowScenario.bugfix.id])
            #expect(start?.id == definition.id && start?.revision == 7 && start?.scenarioID == AgentWorkflowScenario.bugfix.id)
        }

        @Test
        func blankNewWorkflowRequiresNameAndStepBeforeSaving() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            var saved: AgentWorkflowDefinition?
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .attachments: response.attachments = []
                case let .save(definition, expectedRevision, _):
                    #expect(expectedRevision == nil)
                    try AgentWorkflowWire.validate(definition)
                    saved = definition
                    response.definition = definition
                default: Issue.record("Unexpected request")
                }
                return response
            }
            let blank = AgentWorkflowDefinition(name: "", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID())
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 800, height: 1_200), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowEditor(
                endpoint: endpoint,
                definition: blank,
                isNew: true,
                createAgent: nil,
                initialBlank: true
            ))
            window.orderBack(nil)
            defer { window.close() }

            try await wait("Blank editor opens with empty required name") {
                element("workflow-name-required-hint", in: window) != nil && textField("workflow-name-field", in: window)?.stringValue == ""
            }
            #expect(try !isEnabled(#require(element("workflow-editor-save", in: window))))

            try await click("workflow-add-content-step", in: window)
            try await setTextField("workflow-name-field", to: "Custom workflow", in: window)
            try await wait("Save unlocks after entering name and adding a step") {
                element("workflow-editor-save", in: window).map(isEnabled) == true
            }
            try await click("workflow-editor-save", in: window)
            try await wait { saved != nil }
            let definition = try #require(saved)
            #expect(definition.name == "Custom workflow")
            #expect(definition.nodes.count == 1)
            #expect(definition.isBuiltIn == nil)
        }

        @Test
        func unnamedTemplateAllowsReorderingStepsWhileKeepingSaveDisabled() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            var draft = try AgentWorkflowScenario.feature.definition(hostID: hostID)
            draft.name = ""
            let firstStep = draft.nodes[0]
            let secondStep = draft.nodes[1]
            var saved: AgentWorkflowDefinition?
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .attachments: response.attachments = []
                case let .save(definition, _, _):
                    try AgentWorkflowWire.validate(definition)
                    saved = definition
                    response.definition = definition
                default: Issue.record("Unexpected request")
                }
                return response
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 800, height: 1_400), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowEditor(
                endpoint: endpoint,
                definition: draft,
                isNew: true,
                createAgent: nil,
                onStart: { _ in },
                initialScenario: .feature
            ))
            window.orderBack(nil)
            defer { window.close() }

            try await wait("Unnamed editor ready with reorder control") {
                element("workflow-name-required-hint", in: window) != nil
                    && element("workflow-step-toggle-\(firstStep.id)-reorder", in: window) != nil
                    && element("workflow-step-toggle-\(secondStep.id)", in: window) != nil
            }
            #expect(try !isEnabled(#require(element("workflow-editor-save", in: window))))
            #expect(try !isEnabled(#require(element("workflow-save-and-run", in: window))))
            let initialFirstY = try frame(#require(element("workflow-step-toggle-\(firstStep.id)", in: window))).midY
            let initialSecondY = try frame(#require(element("workflow-step-toggle-\(secondStep.id)", in: window))).midY
            #expect(initialFirstY > initialSecondY)

            @MainActor
            final class ReorderMenuSelector: NSObject {
                var selected = false
                @objc
                func opened(_ notification: Notification) {
                    guard let menu = notification.object as? NSMenu else { return }
                    if let index = menu.items.firstIndex(where: { $0.title == "Move later" }) {
                        selected = true
                        menu.performActionForItem(at: index)
                    }
                    menu.cancelTracking()
                }
            }
            let menuSelector = ReorderMenuSelector()
            NotificationCenter.default.addObserver(
                menuSelector,
                selector: #selector(ReorderMenuSelector.opened(_:)),
                name: NSMenu.didBeginTrackingNotification,
                object: nil
            )
            defer { NotificationCenter.default.removeObserver(menuSelector) }

            try await click("workflow-step-toggle-\(firstStep.id)-reorder", in: window)
            #expect(menuSelector.selected)

            try await wait("First two steps swap without error alert") {
                guard
                    let firstNode = element("workflow-step-toggle-\(firstStep.id)", in: window),
                    let secondNode = element("workflow-step-toggle-\(secondStep.id)", in: window),
                    let firstY = try? frame(firstNode).midY,
                    let secondY = try? frame(secondNode).midY
                else { return false }
                return secondY > firstY
            }
            #expect(window.sheets.isEmpty)
            #expect(textField("workflow-name-field", in: window)?.stringValue == "")
            #expect(element("workflow-name-required-hint", in: window) != nil)
            #expect(try !isEnabled(#require(element("workflow-editor-save", in: window))))
            #expect(try !isEnabled(#require(element("workflow-save-and-run", in: window))))

            try await setTextField("workflow-name-field", to: "Reordered feature", in: window)
            try await wait("Save unlocks after naming") {
                element("workflow-editor-save", in: window).map(isEnabled) == true
                    && element("workflow-save-and-run", in: window).map(isEnabled) == true
            }
            try await click("workflow-editor-save", in: window)
            try await wait { saved != nil }
            let persisted = try #require(saved)
            #expect(persisted.name == "Reordered feature")
            #expect(persisted.nodes.prefix(2).map(\.id) == [secondStep.id, firstStep.id])
        }

        @Test
        func builtInConfigurationViewHidesEditAndDeleteAndOffersDuplicate() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let builtIn = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID)
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = builtIn
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .attachments: response.attachments = []
                default: Issue.record("Read-only preset detail must not mutate state")
                }
                return response
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 800, height: 1_200), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowConfigurationView(
                    endpoint: endpoint,
                    hostID: hostID,
                    definitionID: builtIn.id,
                    openAgent: { _ in },
                    createAgent: nil
                )
            })
            window.orderBack(nil)
            defer { window.close() }
            try await wait("Built-in configuration details loaded with Duplicate button") {
                element("workflow-duplicate-configuration", in: window) != nil
            }
            #expect(element("workflow-edit-configuration", in: window) == nil)
            #expect(element("workflow-delete-configuration", in: window) == nil)
        }

        @Test(arguments: [
            "pending", "save-legacy-pending", "save-after-timeout", "cancel-after-timeout", "save-timeout-in-editor", "cancel-timeout-in-editor",
            "save-catalog-timeout-in-editor", "cancel-catalog-timeout-in-editor",
        ])
        func configurationAndEditorShareReads(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let instance = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 42, processRuntimeID: "42:start",
                workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%0", conversationID: "native", displayName: "Project · Developer", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            let node = AgentWorkflowNode(name: "Develop", agentInstanceID: instance.id)
            let attachment = AgentWorkflowAttachment(
                id: UUID(), name: "diagram.png", mediaType: "image/png", byteCount: 900, sha256: String(repeating: "a", count: 64)
            )
            var definition = AgentWorkflowDefinition(
                name: "Saved workflow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id,
                initialInput: .init(text: "Task", attachmentIDs: [attachment.id])
            )
            if !mode.contains("legacy") {
                definition.rememberTargets(from: [instance])
            }
            let catalogTimesOut = mode.contains("catalog-")
            let attachmentTimesOut = !mode.hasSuffix("pending") && !catalogTimesOut
            let timeoutInEditor = mode.hasSuffix("-in-editor")
            let shouldSave = mode.hasPrefix("save-")
            let timeout = "Attachment request timed out."
            let catalogError = "Agent directory request timed out."
            let history = AsyncStream<Void>.makeStream()
            let attachments = AsyncStream<Void>.makeStream()
            let catalog = AsyncStream<Void>.makeStream()
            defer {
                history.continuation.finish()
                attachments.continuation.finish()
                catalog.continuation.finish()
            }
            var requestedHistory = false
            var definitionReads = 0
            var attachmentReads = 0
            var catalogReads = 0
            var saved: AgentWorkflowDefinition?
            var openedAgent: AgentWorkflowInstance?
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    response.definitions = .init(items: [.init(definition)], nextOffset: nil)
                case .runs:
                    requestedHistory = true
                    for await _ in history.stream { }
                    response.runs = .init(items: [], nextOffset: nil)
                case .definition:
                    definitionReads += 1
                    response.definition = saved ?? definition
                case let .attachments(ids):
                    #expect(ids == [attachment.id])
                    attachmentReads += 1
                    if attachmentReads == 1 {
                        for await _ in attachments.stream { }
                        if attachmentTimesOut {
                            throw AgentWorkflowError(timeout)
                        }
                    }
                    response.attachments = [attachment]
                case .catalog:
                    catalogReads += 1
                    if catalogReads == 1 {
                        for await _ in catalog.stream { }
                        if catalogTimesOut {
                            throw AgentWorkflowError(catalogError)
                        }
                    }
                    response.instances = .init(items: [instance], nextOffset: nil)
                case let .save(draft, _, _):
                    saved = draft
                    response.definition = draft
                default:
                    Issue.record("Unexpected workflow request.")
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            navigation.path = [.host(endpoint.id)]
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowsView(endpoints: { [endpoint] }, openAgent: { _, _ in }, navigation: navigation)
                .environment(\.scenePhase, .active))
            window.orderBack(nil)
            defer { window.close() }

            try await wait("Configuration must appear before run history returns") {
                requestedHistory && element("workflow-quick-start-\(definition.id)", in: window) != nil
            }
            let detailWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            detailWindow.isReleasedWhenClosed = false
            detailWindow.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowConfigurationView(endpoint: endpoint, hostID: hostID, definitionID: definition.id, openAgent: { openedAgent = $0 }, createAgent: nil)
            })
            detailWindow.orderBack(nil)
            defer { detailWindow.close() }
            func shows(_ text: String, in window: NSWindow) -> Bool {
                element(text, in: window, attributeName: "accessibilityValue") != nil
                    || element(text, in: window, attributeName: "accessibilityLabel") != nil
            }
            try await wait("Configuration must request its definition") { definitionReads == 1 }
            try await wait("Configuration must request its attachment metadata") { attachmentReads > 0 }
            try await wait("Configuration must request its Agent directory") { catalogReads > 0 }
            try await wait("Configuration details must appear while Agent and attachment reads are pending") {
                element("Start workflow…", in: detailWindow, attributeName: "accessibilityLabel") != nil
            }
            #expect(element("workflow-diagram", in: detailWindow) != nil)
            #expect(element("workflow-diagram-step-\(node.id)", in: detailWindow) != nil)
            if attachmentTimesOut, !timeoutInEditor {
                attachments.continuation.finish()
                try await wait("The detail must show the first attachment error") { shows(timeout, in: detailWindow) }
            }
            try await click("workflow-edit-configuration", in: detailWindow)
            try await wait { element("workflow-editor-save", in: detailWindow) != nil }
            let editor = try #require(detailWindow.sheets.first)
            if !attachmentTimesOut || timeoutInEditor {
                #expect(attachmentReads == 1)
            }
            #expect(catalogReads == 1)
            catalog.continuation.finish()
            if catalogTimesOut {
                try await wait("The shared directory request must fail during editing") { shows(catalogError, in: editor) }
            } else {
                try await click("workflow-agents-toggle", in: editor)
                try await wait("The editor must show the Agent after the catalog returns") {
                    shows(instance.displayName, in: editor)
                }
            }
            attachments.continuation.finish()
            if attachmentTimesOut, timeoutInEditor {
                try await wait("The shared attachment request must fail during editing") { shows(timeout, in: editor) }
                #expect(attachmentReads == 1)
            } else {
                try await click("workflow-initial-task-toggle", in: editor)
                try await wait("The editor must show the saved attachment name") {
                    guard let button = element("workflow-remove-attachment-\(attachment.id)", in: editor) else { return false }
                    return attribute("accessibilityLabel", from: button) as? String == "Remove \(attachment.name)"
                }
            }
            if shouldSave {
                try await click("workflow-editor-save", in: editor)
            } else {
                try await click("Cancel", in: editor, attributeName: "accessibilityLabel")
            }
            try await wait { detailWindow.sheets.isEmpty }
            try await wait("The detail must show the attachment after returning from the editor") {
                definitionReads == 2 && shows(attachment.name, in: detailWindow)
            }
            if catalogTimesOut {
                try await wait("Returning to the detail must recover the Agent after a directory timeout") {
                    catalogReads > 1 && showsAgent(instance, in: detailWindow)
                }
                #expect(openedAgent == nil)
                #expect(!shows(catalogError, in: detailWindow))
            }
            #expect(!shows(timeout, in: detailWindow))
            #expect(attachmentReads == (attachmentTimesOut ? 2 : 1))
            #expect(catalogReads == (catalogTimesOut ? 2 : 1))
            #expect((saved != nil) == shouldSave)
        }

        @Test(arguments: ["leave", "leave-with-editor", "replace", "rebind", "replace-while-reading", "rebind-while-reading", "replace-found-while-reading"])
        func configurationCatalogFollowsPresentationAndBindings(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let agents = ["Original", "Replacement"].enumerated().map { index, name in
                AgentWorkflowInstance(
                    hostID: hostID, pluginID: "codex", processID: Int32(42 + index), processRuntimeID: "fixture:\(index)",
                    workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                    paneID: "%\(index)", conversationID: "native-\(index)", displayName: name, workingDirectory: "/work",
                    capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
                )
            }
            var node = AgentWorkflowNode(name: "Develop", agentInstanceID: agents[0].id)
            var definition = AgentWorkflowDefinition(name: "Saved workflow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.rememberTargets(from: agents)
            let firstPage = AsyncStream<Void>.makeStream()
            defer { firstPage.continuation.finish() }
            let leaving = mode.hasPrefix("leave")
            let changingWhileReading = mode.hasSuffix("-while-reading")
            let firstPageHasReplacement = mode == "replace-found-while-reading"
            var catalogOffsets: [Int] = []
            var cancelled = false
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = definition
                case let .catalog(offset):
                    catalogOffsets.append(offset)
                    if leaving || changingWhileReading, catalogOffsets.count == 1 {
                        for await _ in firstPage.stream { }
                        cancelled = Task.isCancelled
                        response.instances = .init(items: firstPageHasReplacement ? agents : [agents[0]], nextOffset: leaving ? 1 : nil)
                    } else {
                        response.instances = .init(items: [agents[definition.revision == 1 ? 0 : 1]], nextOffset: nil)
                    }
                default:
                    Issue.record("Unexpected workflow request.")
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            navigation.isPresented = true
            var openedAgent: AgentWorkflowInstance?
            let detail = AgentWorkflowConfigurationView(endpoint: endpoint, hostID: hostID, definitionID: definition.id, openAgent: { openedAgent = $0 }, createAgent: nil)
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ConfigurationPresentation(detail: detail, navigation: navigation))
            window.orderBack(nil)
            defer { window.close() }
            try await wait { catalogOffsets == [0] }
            if leaving {
                if mode == "leave-with-editor" {
                    try await click("workflow-edit-configuration", in: window)
                    try await wait { element("workflow-editor-save", in: window) != nil }
                }
                navigation.isPresented = false
                try await wait("Leaving the detail must cancel the pending catalog request") { cancelled }
                #expect(catalogOffsets == [0])
                return
            }

            try await click("workflow-edit-configuration", in: window)
            try await wait { element("workflow-editor-save", in: window) != nil }
            let editor = try #require(window.sheets.first)
            definition.revision = 2
            definition.initialInput.text = "Revision two"
            if mode.hasPrefix("replace") {
                node.agentInstanceID = agents[1].id
                definition.nodes = [node]
                definition.rememberTargets(from: agents)
            } else {
                definition.agentTargets = [agents[0].id: agents[1].target]
            }
            try await click("Cancel", in: editor, attributeName: "accessibilityLabel")
            try await wait { window.sheets.isEmpty }
            if changingWhileReading {
                try await wait("The new configuration must arrive while the old directory request is still pending") {
                    element(definition.initialInput.text, in: window, attributeName: "accessibilityValue") != nil
                        || element(definition.initialInput.text, in: window, attributeName: "accessibilityLabel") != nil
                }
                #expect(catalogOffsets == [0])
                firstPage.continuation.finish()
            }
            try await wait("The new Agent must be displayed after the configuration reloads") { showsAgent(agents[1], in: window) }
            #expect(element("workflow-open-agent-\(node.id)", in: window) == nil)
            #expect(openedAgent == nil)
            #expect(catalogOffsets == (firstPageHasReplacement ? [0] : [0, 0]))
        }

        @Test(arguments: [false, true], [false, true])
        func returningToConfigurationDisplaysRecoveredAgentWithoutOpeningIt(missing: Bool, save: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let agent = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 42, processRuntimeID: "fixture:start",
                workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%0", conversationID: "native", displayName: "Developer", workingDirectory: "/work",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )
            var unavailable = agent
            unavailable.readiness = .unavailable
            let initialCatalog = missing ? [] : [unavailable]
            let node = AgentWorkflowNode(name: "Develop", agentInstanceID: agent.id)
            var definition = AgentWorkflowDefinition(name: "Saved workflow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.rememberTargets(from: [agent])
            var recovered = false
            var catalogReads = 0
            var openedAgent: AgentWorkflowInstance?
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = definition
                case .catalog:
                    catalogReads += 1
                    response.instances = .init(items: recovered ? [agent] : initialCatalog, nextOffset: nil)
                case let .save(draft, _, _):
                    definition = draft
                    definition.revision += 1
                    response.definition = definition
                default:
                    Issue.record("Unexpected workflow request.")
                }
                return response
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowConfigurationView(endpoint: endpoint, hostID: hostID, definitionID: definition.id, openAgent: { openedAgent = $0 }, createAgent: nil)
            })
            window.orderBack(nil)
            defer { window.close() }
            try await wait { catalogReads == 1 }
            #expect(element("workflow-open-agent-\(node.id)", in: window) == nil)
            #expect(openedAgent == nil)
            try await click("workflow-edit-configuration", in: window)
            try await wait { element("workflow-editor-save", in: window) != nil }
            let editor = try #require(window.sheets.first)
            #expect(catalogReads == 1)
            recovered = true
            if save {
                try await click("workflow-editor-save", in: editor)
            } else {
                try await click("Cancel", in: editor, attributeName: "accessibilityLabel")
            }
            try await wait { window.sheets.isEmpty }
            try await wait("Returning to the detail must show the recovered Agent") { showsAgent(agent, in: window) }
            let step = try #require(element("workflow-configuration-step-\(node.id)", in: window))
            #expect(!press(step))
            #expect(element("workflow-configuration-preview-\(node.id)", in: window) != nil)
            #expect(openedAgent == nil)
            #expect(catalogReads == 2)
            try await click("workflow-configuration-preview-\(node.id)", in: window)
            try await wait("Step input preview must remain available without opening an Agent") {
                element("No initial or preset attachments for this task.", in: window, attributeName: "accessibilityLabel") != nil
                    || element("No initial or preset attachments for this task.", in: window, attributeName: "accessibilityValue") != nil
            }
            #expect(openedAgent == nil)
        }

        private struct ConfigurationPresentation: View {
            let detail: AgentWorkflowConfigurationView
            let navigation: AgentWorkflowNavigation

            var body: some View {
                NavigationStack {
                    if navigation.isPresented {
                        detail
                    }
                }
            }
        }

        @Test
        func addingExistingAgentsKeepsEachBindingAndNeverLoadsCreation() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let instances = (0..<3).map { index in
                AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: Int32(index + 42), processRuntimeID: "runtime-\(index)", workspacePane: .init(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%\(index)", conversationID: "conversation-\(index)", displayName: "Agent \(index)", workingDirectory: "/fixture/\(index)", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)
            }
            let node = AgentWorkflowNode(name: "Instructions", content: .init(text: "Task"), initialTask: .omit)
            let definition = AgentWorkflowDefinition(name: "Repeated Agent selection", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var creationReads = 0
            var saved: [AgentWorkflowDefinition] = []
            let endpoint = AgentWorkflowEndpoint(id: "participant-fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog: response.instances = .init(items: instances, nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .attachments: response.attachments = []
                case let .save(value, _, _):
                    try AgentWorkflowWire.validate(value)
                    saved.append(value)
                    response.definition = value
                default: Issue.record("Unexpected participant request")
                }
                return response
            }
            let host = NSHostingView(rootView: AgentWorkflowEditor(endpoint: endpoint, definition: definition, isNew: false, createAgent: { _ in
                creationReads += 1
                throw AgentWorkflowError("Existing Agent selection must not load new-Agent options")
            }, initialInstances: instances))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            try await click("workflow-agents-toggle", in: window)
            for index in 0..<2 {
                try await addExistingAgent(instances[index], in: window)
                #expect(creationReads == 0)
                try await click("workflow-editor-save", in: window)
                try await wait { saved.count == index + 1 }
                let value = saved[index]
                #expect(value.agents.count == index + 1)
                #expect(value.agents.compactMap { value.instance(for: $0.id, in: instances)?.id } == Array(instances.prefix(index + 1)).map(\.id))
                #expect(value.nodes == [node])
                if index == 1 {
                    #expect(value.agents.first?.id == saved[0].agents.first?.id)
                }
            }
            try await click("workflow-add-role", in: window)
            try await click("Add existing Agent", in: window, attributeName: "accessibilityLabel")
            try await wait { element("workflow-choose-agent-\(instances[2].id)", in: window) != nil }
            #expect(element("workflow-choose-agent-\(instances[0].id)", in: window) == nil)
            #expect(element("workflow-choose-agent-\(instances[1].id)", in: window) == nil)
            try await click("workflow-agent-picker-cancel", in: window)
            try await wait { window.sheets.isEmpty }
            #expect(creationReads == 0)
        }

        @Test
        func copiedStepsBindSameNamedAgentsByDirectoryAndPane() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let instances = [0, 1].map { index in
                AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: Int32(index + 42), processRuntimeID: "runtime-\(index)", workspacePane: .init(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%\(index)", conversationID: "conversation-\(index)", displayName: "demo · work", workingDirectory: "/repo-a", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)
            }
            var original = AgentWorkflowDefinition(name: "Review loop", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID(), initialInput: .init(text: "Old task", attachmentIDs: [UUID()]))
            TestReviewLoopDefinition.apply(to: &original, developerID: UUID(), reviewerID: UUID())
            original.nodes[2].input.attachmentIDs = [UUID()]
            let copy = original.duplicated()
            var saved: AgentWorkflowDefinition?
            let endpoint = AgentWorkflowEndpoint(id: "copy-editor-fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog: response.instances = .init(items: instances, nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case let .save(value, revision, _):
                    #expect(revision == nil)
                    try AgentWorkflowWire.validate(value)
                    saved = value
                    response.definition = value
                default: Issue.record("A copied draft must not load old images or start a workflow")
                }
                return response
            }
            let hosting = NSHostingView(rootView: AgentWorkflowEditor(endpoint: endpoint, definition: copy, isNew: true, createAgent: nil))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            try await click("workflow-agents-toggle", in: window)
            for (role, instance) in zip(copy.agents, [instances[1], instances[0]]) {
                try await click("workflow-role-agent-\(role.id)", in: window)
                try await click("workflow-choose-agent-\(instance.id)", in: window)
                try await wait { window.sheets.isEmpty }
            }
            try await click("workflow-agents-toggle", in: window)
            try await click("workflow-editor-save", in: window)
            try await wait { saved != nil }
            let value = try #require(saved)
            #expect(value.id == copy.id && value.id != original.id)
            #expect(value.agentInstanceIDs.count == 2)
            #expect(Set(value.agents.compactMap { value.instance(for: $0.id, in: instances)?.id }) == Set(instances.map(\.id)))
            #expect(value.agentInstanceIDs.isDisjoint(with: instances.map(\.id)))
            #expect(value.instance(for: value.nodes[0].agentInstanceID, in: instances)?.id == instances[1].id)
            #expect(value.instance(for: value.nodes[2].agentInstanceID, in: instances)?.id == instances[0].id)
            #expect(value.nodes.enumerated().filter { $0.offset != 2 }.allSatisfy { $0.element.agentInstanceID == value.nodes[0].agentInstanceID })
            #expect(value.initialInput == .init() && value.attachmentIDs.isEmpty)
            #expect(value.nodes.map(\.input.text) == original.nodes.map(\.input.text))
            #expect(value.edges == original.edges && value.loop == original.loop)
            #expect(value.nodes.map(\.completion) == original.nodes.map(\.completion))
        }

        @Test(arguments: ["unchanged", "edit", "import", "restart"])
        func compactOverviewEditsOneStepAndPreservesCollapsedSettings(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let edit = mode == "edit"
            let hostID = UUID()
            let instances = ["Developer", "Reviewer"].enumerated().map { index, name in
                AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: Int32(index + 42), processRuntimeID: "runtime-\(index)", workspacePane: .init(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%\(index)", conversationID: "conversation-\(index)", displayName: name, workingDirectory: "/fixture", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)
            }
            let catalog = mode == "restart" ? instances.map { old in
                var pane = old.workspacePane
                pane.serverID = "restarted-server"
                return AgentWorkflowInstance(
                    hostID: old.hostID,
                    pluginID: old.pluginID,
                    processID: old.processID + 100,
                    processRuntimeID: "restarted-\(old.processRuntimeID)",
                    workspacePane: pane,
                    paneID: old.paneID,
                    conversationID: old.conversationID,
                    displayName: old.displayName,
                    workingDirectory: old.workingDirectory,
                    capabilities: old.capabilities,
                    readiness: .ready
                )
            } : instances
            let image = AgentWorkflowAttachment(id: UUID(), name: "task.png", mediaType: "image/png", byteCount: 100, sha256: String(repeating: "a", count: 64))
            var definition = AgentWorkflowDefinition(name: "Develop, review and repair", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID(), initialInput: .init(text: "Build the requested feature", attachmentIDs: [image.id]))
            TestReviewLoopDefinition.apply(to: &definition, developerID: instances[0].id, reviewerID: instances[1].id)
            definition.nodes[0].input.text = "Initial development instructions"
            definition.nodes[0].modelSelection = .init(model: "configured-model", effort: "high")
            definition.nodes[3].input.attachmentIDs = [image.id]
            definition.rememberTargets(from: instances)
            let original = definition
            try AgentWorkflowWire.validate(original)
            var saved: AgentWorkflowDefinition?
            var loaded = false
            var imageAttempts = 0
            var firstImageBytes = Data()
            var importedImage: AgentWorkflowAttachment?
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                #expect(request.expectedHostID == hostID)
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog:
                    response.instances = .init(items: catalog, nextOffset: nil)
                    loaded = true
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .attachments: response.attachments = [image]
                case let .uploadAttachment(.image(id, name, mediaType, bytes, sha256)):
                    #expect(mode == "import")
                    imageAttempts += 1
                    if imageAttempts == 1 {
                        firstImageBytes = bytes
                        throw AgentWorkflowError("Fixture upload failed")
                    }
                    #expect(bytes == firstImageBytes)
                    let attachment = AgentWorkflowAttachment(id: id, name: name, mediaType: mediaType, byteCount: Int64(bytes.count), sha256: sha256)
                    importedImage = attachment
                    response.uploadedOffset = bytes.count
                    response.attachments = [attachment]
                case .uploadAttachment(.cancel): response.uploadedOffset = 0
                case .discardAttachments: break
                case let .save(value, revision, _):
                    #expect(revision == original.revision)
                    saved = value
                    response.definition = value
                default: Issue.record("Unexpected editor request: \(request.operation)")
                }
                return response
            }
            let hosting = NSHostingView(rootView: AgentWorkflowEditor(endpoint: endpoint, definition: original, isNew: false, createAgent: nil))
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            try await wait { loaded }
            #expect(inputs(in: hosting).isEmpty)
            for node in original.nodes {
                #expect(element("workflow-step-toggle-\(node.id)", in: window) != nil)
                #expect(element("workflow-step-toggle-\(node.id)-reorder", in: window) != nil)
            }
            try capture(hosting, name: "compact-overview")
            let first = original.nodes[0]
            let second = original.nodes[1]
            try await click("workflow-step-toggle-\(first.id)", in: window)
            try await wait("First step should expose one instruction editor") { inputs(in: hosting).count == 1 }
            let input = try #require(inputs(in: hosting).first)
            #expect(input.string == first.input.text)
            #expect(element("workflow-step-options-\(first.id)", in: window) == nil)
            let orderedControls = ["workflow-step-upstream-", "workflow-step-preview-", "workflow-model-", "workflow-step-completion-", "workflow-step-allows-finish-"].map { $0 + first.id.uuidString }
            let bounds = try orderedControls.map { try frame(#require(element($0, in: window))) }
            for (upper, lower) in zip(bounds, bounds.dropFirst()) {
                #expect(upper.midY > lower.midY)
            }
            if mode == "import" {
                let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
                input.receive?([.image(.init(data: png, format: .png))])
                try await wait("Failed imports should stay visible for retry") { element("workflow-image-retry", in: window) != nil }
                for id in ["workflow-step-toggle-\(second.id)", "workflow-step-toggle-\(first.id)-remove", "workflow-step-toggle-\(second.id)-remove", "workflow-add-agent-step", "workflow-add-content-step"] {
                    let control = try #require(element(id, in: window))
                    let enabled = NSSelectorFromString("isAccessibilityEnabled")
                    let method = try #require(control.method(for: enabled))
                    #expect(!unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(control, enabled))
                }
                try await click("workflow-add-content-step", in: window)
                #expect(inputs(in: hosting).count == 1 && inputs(in: hosting).first?.string == first.input.text)
                #expect(imageAttempts == 1 && element("workflow-image-retry", in: window) != nil)
                try await click("workflow-image-retry", in: window)
                try await wait("Retry should upload the retained image without selecting it again") {
                    imageAttempts == 2 && importedImage != nil && element("workflow-image-retry", in: window) == nil
                }
            }
            if edit {
                input.string = "Updated instructions, kept after switching steps"
                input.delegate?.textDidChange?(Notification(name: NSText.didChangeNotification, object: input))
            }
            try await click("workflow-step-toggle-\(second.id)", in: window)
            try await wait("Switching steps should show only the second step's instructions") { inputs(in: hosting).count == 1 && inputs(in: hosting).first?.string == second.input.text }
            #expect(element("workflow-step-options-\(second.id)", in: window) == nil)
            #expect(element("workflow-model-\(second.id)", in: window) != nil)
            #expect(element("Original task", in: window, attributeName: "accessibilityLabel") == nil)
            #expect(element("Run as", in: window, attributeName: "accessibilityLabel") == nil)
            try await click("workflow-step-upstream-\(second.id)", in: window)
            try capture(hosting, name: "expanded-step-options")
            try await click("workflow-step-toggle-\(first.id)", in: window)
            try await wait { inputs(in: hosting).count == 1 }
            #expect(inputs(in: hosting).first?.string == (edit ? "Updated instructions, kept after switching steps" : first.input.text))
            try capture(hosting, name: "expanded-step")
            try await click("workflow-initial-task-toggle", in: window)
            try await wait { inputs(in: hosting).count == 2 }
            try await click("workflow-initial-task-toggle", in: window)
            try await click("workflow-agents-toggle", in: window)
            #expect(element("Role name", in: window, attributeName: "accessibilityLabel") == nil)
            try await click("workflow-agents-toggle", in: window)
            try await click("workflow-execution-toggle", in: window)
            try await click("workflow-execution-toggle", in: window)
            try await click("workflow-editor-save", in: window)
            try await wait { saved != nil }
            var expected = original
            // Refreshing the runtime catalog must not rewrite participant or node references.
            expected.agentTargets = Dictionary(uniqueKeysWithValues: original.agents.enumerated().map {
                ($0.element.agentInstanceID, catalog[$0.offset].target)
            })
            expected.migrateToRoles(from: catalog)
            if edit {
                expected.nodes[0].input.text = "Updated instructions, kept after switching steps"
            }
            if let importedImage {
                expected.nodes[0].input.attachmentIDs.append(importedImage.id)
            }
            #expect(saved == expected)
        }

        @Test(arguments: [false, true])
        func newStepsOpenForEditingAndContentWorkflowsDoNotExpandAgentManagement(empty: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Original content", content: .init(text: "Original instructions"))
            let definition = AgentWorkflowDefinition(name: "Content workflow", hostID: hostID, nodes: empty ? [] : [node], edges: [], entryNodeID: node.id)
            var loaded = false
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog:
                    response.instances = .init(items: [], nextOffset: nil)
                    loaded = true
                case .attachments: response.attachments = []
                default: Issue.record("Unexpected content editor request")
                }
                return response
            }
            let hosting = NSHostingView(rootView: AgentWorkflowEditor(endpoint: endpoint, definition: definition, isNew: empty, createAgent: nil))
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 600, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            try await wait { loaded }
            #expect(element("Refresh Agents", in: window, attributeName: "accessibilityLabel") == nil)
            #expect(inputs(in: hosting).isEmpty)
            try await click("workflow-add-content-step", in: window)
            try await wait("A new step should open its instruction editor") { inputs(in: hosting).count == 1 }
            #expect(inputs(in: hosting).first?.string == "")
        }

        @Test(arguments: [AgentWorkflowNode.Kind.agent, .content], [nil, .omit, .text, .textAndAttachments] as [AgentWorkflowNode.InitialTask?])
        func initialTaskSwitchPreservesSavedPoliciesUntilChanged(kind: AgentWorkflowNode.Kind, policy: AgentWorkflowNode.InitialTask?) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let instance = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 42, processRuntimeID: "fixture", workspacePane: .init(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "fixture", displayName: "Reviewer", workingDirectory: "/fixture", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)
            let entry = AgentWorkflowNode(name: "Start", content: .init(text: "Start"), initialTask: .omit)
            let step = kind == .agent
                ? AgentWorkflowNode(name: "Review", agentInstanceID: instance.id, input: .init(text: "Review"), initialTask: policy)
                : AgentWorkflowNode(name: "Review", content: .init(text: "Review"), initialTask: policy)
            let image = UUID()
            let definition = AgentWorkflowDefinition(name: "Initial task switch", hostID: hostID, nodes: [entry, step], edges: [.init(source: entry.id, target: step.id, includesResult: false)], entryNodeID: entry.id, initialInput: .init(text: "Original task", attachmentIDs: [image]))
            var saved: [AgentWorkflowDefinition] = []
            let endpoint = AgentWorkflowEndpoint(id: "initial-task-fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .attachments: response.attachments = []
                case let .save(value, _, _):
                    try AgentWorkflowWire.validate(value)
                    saved.append(value)
                    response.definition = value
                default: Issue.record("Unexpected initial task editor request")
                }
                return response
            }
            let originalPolicy = definition.initialTask(for: step)
            let policies: [AgentWorkflowNode.InitialTask] = [originalPolicy, originalPolicy == .omit ? .textAndAttachments : .omit, originalPolicy == .omit ? .omit : .textAndAttachments]
            var current = definition
            for (index, expectedPolicy) in policies.enumerated() {
                let hosting = NSHostingView(rootView: AgentWorkflowEditor(endpoint: endpoint, definition: current, isNew: false, createAgent: nil, initialInstances: [instance]))
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                window.orderBack(nil)
                defer { window.close() }
                try await click("workflow-step-toggle-\(step.id)", in: window)
                try await wait { element("workflow-step-initial-task-\(step.id)", in: window) != nil }
                let preview = try #require(element("workflow-step-preview-\(step.id)", in: window))
                #expect(attribute("accessibilityLabel", from: preview) as? String == (kind == .content ? "Preview output" : "Preview task input"))
                #expect(element("workflow-step-upstream-\(step.id)", in: window) != nil)
                #expect(element("workflow-step-options-\(step.id)", in: window) == nil)
                if index > 0 {
                    try await click("workflow-step-initial-task-\(step.id)", in: window)
                }
                try await click("workflow-editor-save", in: window)
                try await wait { saved.count == index + 1 }
                let value = saved[index]
                let savedStep = try #require(value.nodes.first { $0.id == step.id })
                #expect(savedStep.initialTask == expectedPolicy)
                #expect(value.nodes[0].initialTask == .omit)
                let input = AgentWorkflowPrompt.compose(definition: value, node: savedStep, answers: [], invocationReference: "fixture")
                #expect(input.text.contains("Original task") == (expectedPolicy != .omit))
                #expect(input.attachmentIDs == (expectedPolicy == .textAndAttachments ? [image] : []))
                #expect(definition.nodes[1].initialTask == policy)
                current = value
            }
        }

        @Test(arguments: [false, true], [false, true])
        func addingAgentStepsOnlyOffersConfiguredParticipants(empty: Bool, longName: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let instances = [longName ? String(repeating: "中", count: 86) : "Developer", "Reviewer"].enumerated().map { index, name in
                AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: Int32(index + 42), processRuntimeID: "runtime-\(index)", workspacePane: .init(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%\(index)", conversationID: "conversation-\(index)", displayName: name, workingDirectory: "/fixture", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)
            }
            let content = AgentWorkflowNode(name: "Instructions", content: .init(text: "Build the feature"), initialTask: .textAndAttachments)
            var definition = AgentWorkflowDefinition(name: "Participant selection", hostID: hostID, nodes: empty ? [] : [content], edges: [], entryNodeID: content.id, initialInput: .init(text: "Build the feature"))
            definition.addAgent(instances[0], in: instances)
            var saved: AgentWorkflowDefinition?
            var loaded = false
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog:
                    response.instances = .init(items: instances, nextOffset: nil)
                    loaded = true
                case .attachments: response.attachments = []
                case let .save(value, revision, _):
                    #expect(revision == (empty ? nil : definition.revision))
                    try AgentWorkflowWire.validate(value)
                    saved = value
                    response.definition = value
                default: Issue.record("Unexpected Agent picker request")
                }
                return response
            }
            let hosting = NSHostingView(rootView: AgentWorkflowEditor(endpoint: endpoint, definition: definition, isNew: empty, createAgent: nil))
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            try await wait { loaded }
            try await click("workflow-add-agent-step", in: window)
            try await wait { element("workflow-choose-role-\(definition.agents[0].id)", in: window) != nil }
            #expect(element("workflow-choose-agent-\(instances[1].id)", in: window) == nil)
            if let contentView = window.sheets.first?.contentView {
                try capture(contentView, name: "agent-picker")
            }
            try await click("workflow-role-picker-cancel", in: window)
            try await wait { window.sheets.isEmpty }
            for _ in 0..<2 {
                try await click("workflow-add-agent-step", in: window)
                try await wait { element("workflow-choose-role-\(definition.agents[0].id)", in: window) != nil }
                #expect(element("workflow-choose-agent-\(instances[1].id)", in: window) == nil)
                try await click("workflow-choose-role-\(definition.agents[0].id)", in: window)
                try await wait { window.sheets.isEmpty && inputs(in: hosting).count == 1 }
            }
            try capture(hosting, name: "direct-agent-steps")
            try await click("workflow-editor-save", in: window)
            try await wait { saved != nil }
            let value = try #require(saved)
            #expect(value.nodes.count == (empty ? 2 : 3))
            let participantID = try #require(value.agents.first?.id)
            #expect(value.agents.count == 1 && participantID != instances[0].id)
            #expect(value.instance(for: participantID, in: instances)?.id == instances[0].id)
            #expect(value.agents.allSatisfy { $0.name.utf8.count <= 256 })
            #expect(value.nodes.allSatisfy { $0.name.utf8.count <= 256 })
            #expect(value.nodes.suffix(2).allSatisfy { $0.agentInstanceID == participantID })
            #expect(value.edges == zip(value.nodes, value.nodes.dropFirst()).map { .init(source: $0.0.id, target: $0.1.id) })
            #expect(value.entryNodeID == value.nodes.first?.id)
            #expect(value.nodes.first?.initialTask == .textAndAttachments)
            #expect(value.nodes.last?.initialTask == .omit)
        }

        @Test(arguments: [false, true])
        func restartedAgentStepsKeepTheOriginalParticipantID(bindUnassignedStep: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let original = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 100, processRuntimeID: "original", workspacePane: .init(serverID: "original-server", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "A", displayName: "Original", workingDirectory: "/fixture", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)
            let live = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 200, processRuntimeID: "restarted", workspacePane: .init(serverID: "new-server", sessionID: UUID(), windowID: UUID(), paneID: original.workspacePane.paneID), paneID: "%8", conversationID: "B", displayName: "Current Agent", workingDirectory: "/fixture", capabilities: original.capabilities, readiness: .ready)
            let unrelated = AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: 300, processRuntimeID: "unrelated", workspacePane: .init(serverID: "new-server", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%9", conversationID: "C", displayName: "Unrelated", workingDirectory: "/fixture", capabilities: original.capabilities, readiness: .ready)
            let existing = AgentWorkflowNode(name: "Existing step", agentInstanceID: original.id, initialTask: .textAndAttachments)
            var unassigned = AgentWorkflowNode(name: "Unassigned", agentInstanceID: UUID(), initialTask: .omit)
            unassigned.agentInstanceID = nil
            var definition = AgentWorkflowDefinition(name: "Restarted Agent", hostID: hostID, nodes: bindUnassignedStep ? [existing, unassigned] : [existing], edges: bindUnassignedStep ? [.init(source: existing.id, target: unassigned.id)] : [], entryNodeID: existing.id, participants: [.init(agentInstanceID: original.id, name: original.displayName)])
            definition.rememberTargets(from: [original])
            var saved: AgentWorkflowDefinition?
            var refreshCount = 0
            var available = false
            let endpoint = AgentWorkflowEndpoint(id: "restart-fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog:
                    refreshCount += 1
                    response.instances = .init(items: available ? [live, unrelated] : [unrelated], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .attachments: response.attachments = []
                case let .save(value, _, _):
                    try AgentWorkflowWire.validate(value)
                    saved = value
                    response.definition = value
                default: Issue.record("Unexpected restarted Agent editor request")
                }
                return response
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowEditor(endpoint: endpoint, definition: definition, isNew: false, createAgent: nil))
            window.orderBack(nil)
            defer { window.close() }
            try await wait { refreshCount > 0 }
            let warning = "Some roles have no available Agent"
            try await wait("The missing target must show the unavailable warning") {
                guard
                    let toggle = element("workflow-agents-toggle", in: window),
                    let label = attribute("accessibilityLabel", from: toggle) as? String else { return false }
                return label.contains(warning)
            }
            available = true
            try await click("workflow-agents-toggle", in: window)
            #expect(element("Refresh Agents", in: window, attributeName: "accessibilityLabel") == nil)
            try await click("workflow-role-agent-\(original.id)", in: window)
            try await wait { refreshCount > 1 }
            let refreshesBeforeManualReload = refreshCount
            try await click("Refresh Agents", in: window, attributeName: "accessibilityLabel")
            try await wait { refreshCount > refreshesBeforeManualReload }
            try await wait("The restarted target must clear the unavailable warning") {
                guard
                    refreshCount > 1, let toggle = element("workflow-agents-toggle", in: window),
                    let label = attribute("accessibilityLabel", from: toggle) as? String else { return false }
                return !label.contains(warning)
            }
            try await click("workflow-agent-picker-cancel", in: window)
            try await wait { window.sheets.isEmpty }
            try await click("workflow-agents-toggle", in: window)
            if bindUnassignedStep {
                try await click("workflow-step-toggle-\(unassigned.id)", in: window)
                try await click("workflow-step-role-\(unassigned.id)", in: window)
            } else {
                try await click("workflow-add-agent-step", in: window)
            }
            try await wait { element("workflow-choose-role-\(original.id)", in: window) != nil }
            #expect(element("workflow-choose-agent-\(unrelated.id)", in: window) == nil)
            try await click("workflow-choose-role-\(original.id)", in: window)
            try await wait { window.sheets.isEmpty }
            try await click("workflow-editor-save", in: window)
            try await wait { saved != nil }
            let value = try #require(saved)
            #expect(value.nodes.count == 2)
            #expect(value.agents.map(\.id) == [original.id])
            #expect(value.nodes.allSatisfy { $0.agentInstanceID == original.id })
            #expect(value.agentTargets?[original.id]?.agentID == live.agentID)
            #expect(value.agentTargets?[live.id] == nil)
            #expect(value.instance(for: original.id, in: [live])?.id == live.id)
        }

        @Test(arguments: ["ready", "unavailable", "empty"], [false, true])
        func configuredAgentPickerNeverOffersUnrelatedInstances(state: String, restarted: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            var instances = ["Configured", "Unrelated"].enumerated().map { index, name in
                AgentWorkflowInstance(hostID: hostID, pluginID: "codex", processID: Int32(index + 42), processRuntimeID: "runtime-\(index)", workspacePane: .init(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%\(index)", conversationID: "conversation-\(index)", displayName: name, workingDirectory: "/fixture", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)
            }
            let original = instances[0]
            let node = AgentWorkflowNode(name: "Existing step", agentInstanceID: original.id)
            var definition = AgentWorkflowDefinition(name: "Configured", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, participants: [.init(agentInstanceID: original.id, name: "Configured role")])
            definition.rememberTargets(from: instances)
            if state == "empty" {
                definition.agentTargets?[original.id] = nil
            }
            definition.participants?.append(.init(agentInstanceID: instances[1].id, name: "Other role"))
            definition.agentTargets?[instances[1].id] = instances[1].target

            if restarted {
                instances[0] = .init(hostID: hostID, pluginID: "codex", processID: 200, processRuntimeID: "restarted", workspacePane: .init(serverID: "new-server", sessionID: UUID(), windowID: UUID(), paneID: original.workspacePane.paneID), paneID: "%99", conversationID: "resumed", displayName: "Configured", workingDirectory: "/fixture", capabilities: original.capabilities, readiness: .ready)
            }
            let picker = AgentWorkflowAgentPicker(instances: state == "unavailable" ? [instances[1]] : instances, definition: definition, purpose: .role(original.id), refreshing: false, error: nil, refresh: { }) { _ in
                Issue.record("Inspecting the picker must not select an Agent")
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 500), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: picker)
            window.orderBack(nil)
            defer { window.close() }
            if state == "unavailable" {
                try await wait { element("workflow-agent-picker-empty", in: window) != nil }
                #expect(element("workflow-choose-agent-\(instances[0].id)", in: window) == nil)
            } else {
                try await wait { element("workflow-choose-agent-\(instances[0].id)", in: window) != nil }
                let button = try #require(element("workflow-choose-agent-\(instances[0].id)", in: window))
                #expect((attribute("accessibilityLabel", from: button) as? String)?.contains("Configured") == true)
                #expect((attribute("accessibilityLabel", from: button) as? String)?.contains("Configured role") == false)
            }
            #expect(element("workflow-choose-agent-\(instances[1].id)", in: window) == nil)
        }

        @Test(arguments: ["first", "last", "only"])
        func deleteCollapsedStepRepairsEntryAndLoop(position: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let nodes = (position == "only" ? ["Only"] : ["First", "Second", "Last"]).map { AgentWorkflowNode(name: $0, content: .init(text: $0), initialTask: .omit) }
            let definition = try AgentWorkflowDefinition(
                name: "Remove a step",
                hostID: UUID(),
                nodes: nodes,
                edges: zip(nodes, nodes.dropFirst()).map { .init(source: $0.0.id, target: $0.1.id) },
                entryNodeID: nodes[0].id,
                loop: .init(finalNodeID: #require(nodes.last?.id), maximumRounds: 3, entryNodeID: nodes[0].id)
            )
            var saved: AgentWorkflowDefinition?
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: definition.hostID)
                switch request.operation {
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                case .attachments: response.attachments = []
                case let .save(value, _, _):
                    try AgentWorkflowWire.validate(value)
                    saved = value
                    response.definition = value
                default: Issue.record("Unexpected delete-step request")
                }
                return response
            }
            let host = NSHostingView(rootView: AgentWorkflowEditor(endpoint: endpoint, definition: definition, isNew: false, createAgent: nil))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            let removed = try #require(position == "last" ? nodes.last : nodes.first)
            try await wait { element("workflow-step-toggle-\(removed.id)-remove", in: window) != nil }
            #expect(inputs(in: host).isEmpty)
            try capture(host, name: "step-delete-overview")
            try await click("workflow-step-toggle-\(removed.id)-remove", in: window)
            try await wait { element("workflow-step-toggle-\(removed.id)", in: window) == nil }
            if position == "only" {
                try await click("workflow-add-content-step", in: window)
                try await wait { inputs(in: host).count == 1 }
            }
            try await click("workflow-editor-save", in: window)
            try await wait { saved != nil }
            let value = try #require(saved)
            if position == "only" {
                #expect(value.nodes.count == 1 && value.nodes.first?.kind == .content)
                #expect(value.nodes.first?.id != removed.id)
                #expect(value.edges.isEmpty && value.loop == nil)
                #expect(value.entryNodeID == value.nodes.first?.id)
            } else {
                #expect(value.nodes == nodes.filter { $0.id != removed.id })
                #expect(value.edges == definition.edges.filter { $0.source != removed.id && $0.target != removed.id })
                #expect(value.entryNodeID == value.nodes.first?.id)
                #expect(value.loop?.entryNodeID == value.nodes.first?.id)
                #expect(value.loop?.finalNodeID == value.nodes.last?.id)
                #expect(value.loop?.maximumRounds == 3)
            }
        }

        @Test(arguments: [false, true], [false, true])
        func newAgentSheetUsesToolbarCloseAndPreventsDismissalDuringLaunch(success: Bool, isNew: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let definition = AgentWorkflowDefinition(name: "Launch Agent", hostID: UUID(), nodes: [], edges: [], entryNodeID: UUID())
            let instance = AgentWorkflowInstance(hostID: definition.hostID, pluginID: "codex", processID: 42, processRuntimeID: "created-runtime", workspacePane: .init(serverID: "fixture-server", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%42", conversationID: "created-conversation", displayName: "Created Agent", workingDirectory: "/fixture", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)
            var completed = false
            var launchCount = 0
            var saved: AgentWorkflowDefinition?
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: definition.hostID)
                switch request.operation {
                case .catalog: response.instances = .init(items: completed ? [instance] : [], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .attachments: response.attachments = []
                case let .save(value, _, _):
                    saved = value
                    response.definition = value
                default: Issue.record("Unexpected new-Agent request")
                }
                return response
            }
            var launched = false
            var finish = false
            let creation = AgentWorkflowAgentCreation(hostID: definition.hostID, sessions: [], agents: [.init(id: "codex", name: "Codex"), .init(id: "claude-code", name: "Claude Code")], directorySource: .init(id: "fixture") { _ in
                Issue.record("Opening the launch sheet must not browse directories")
                throw CancellationError()
            }) { _, _ in
                launched = true
                launchCount += 1
                while !finish {
                    try await Task.sleep(for: .milliseconds(10))
                }
                if success {
                    completed = true
                    return .init(paneID: instance.paneID, scope: .init(hostID: definition.hostID, serverID: instance.workspacePane.serverID), pluginID: instance.pluginID)
                }
                throw AgentWorkflowError("Fixture launch failed")
            }
            let host = NSHostingView(rootView: AgentWorkflowEditor(endpoint: endpoint, definition: definition, isNew: isNew, createAgent: { _ in creation }))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { finish = true
                window.close()
            }
            try await wait { element("workflow-agents-toggle", in: window) != nil }
            try await click("workflow-agents-toggle", in: window)
            try await click("workflow-add-role", in: window)
            #expect(element("Refresh Agents", in: window, attributeName: "accessibilityLabel") == nil)
            let existingAgent = try #require(element("Add existing Agent", in: window, attributeName: "accessibilityLabel"))
            let newAgent = try #require(element("New Agent…", in: window, attributeName: "accessibilityLabel"))
            #expect(try frame(newAgent).maxY <= frame(existingAgent).minY)
            try await click("New Agent…", in: window, attributeName: "accessibilityLabel")
            try await wait("New Agent must expose its toolbar close button") { element("workflow-new-agent-close", in: window) != nil }
            try await wait("The launch sheet must show two Agent cards at its initial height") { window.sheets.first?.frame.height ?? 0 >= 600 }
            try await Task.sleep(for: .milliseconds(150))
            let sheet = try #require(window.sheets.first)
            let closeButton = try #require(element("workflow-new-agent-close", in: window))
            let closeBounds = try frame(closeButton)
            #expect(closeBounds.midX > sheet.frame.midX)
            #expect(sheet.frame.maxY - closeBounds.maxY < 100)
            for title in ["Start Codex", "Start Claude Code"] {
                let button = try #require(element(title, in: sheet, attributeName: "accessibilityLabel"))
                let bounds = try frame(button)
                #expect(closeBounds.minY > bounds.maxY)
                #expect(closeBounds.maxY - bounds.minY < sheet.frame.height)
            }
            if let content = window.sheets.first?.contentView {
                try capture(content, name: "workflow-new-agent")
            }
            try await click("workflow-new-agent-close", in: window)
            try await wait("The toolbar X must dismiss the launch sheet") { window.sheets.isEmpty }
            try await Task.sleep(for: .milliseconds(300))
            try await click("New Agent…", in: window, attributeName: "accessibilityLabel")
            try await wait("Reopening must load the Agent form") { element("workflow-new-agent-close", in: window) != nil }
            try await click("Start Codex", in: window, attributeName: "accessibilityLabel")
            try await wait("The Start button must reach the launch operation") { launched }
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            func closeIsEnabled() -> Bool? {
                guard let close = element("workflow-new-agent-close", in: window), let method = close.method(for: selector) else { return nil }
                let enabled = unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
                return enabled(close, selector)
            }
            try await wait("Close must be disabled during launch") { closeIsEnabled() == false }
            finish = true
            if success {
                try await wait("Successful creation must dismiss the outer sheet") { window.sheets.isEmpty }
                #expect(launchCount == 1)
                try await click("workflow-add-agent-step", in: window)
                try await click("Role 1", in: window, attributeName: "accessibilityLabel")
                try await wait { window.sheets.isEmpty }
                try await click("workflow-editor-save", in: window)
                try await wait { saved != nil }
                let value = try #require(saved)
                let participantID = try #require(value.agents.first?.id)
                #expect(value.agents.count == 1 && participantID != instance.id)
                #expect(value.instance(for: participantID, in: [instance])?.id == instance.id)
                #expect(value.nodes.map(\.agentInstanceID) == [participantID])
                #expect(value.creationSession == AgentWorkflowSessionReference(instance.workspacePane))
                #expect(launchCount == 1)
            } else {
                try await wait("Close must become enabled after the launch fails") { closeIsEnabled() == true }
                try await click("workflow-new-agent-close", in: window)
                try await wait("The toolbar X must dismiss after a failed launch") { window.sheets.isEmpty }
                #expect(launchCount == 1)
            }
        }

        @Test(arguments: [false, true])
        func executionExposesRepeatEntryAndPreservesLaterStarts(repeating: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let nodes = ["First", "Second", "Last"].map { AgentWorkflowNode(name: $0, content: .init(text: $0), initialTask: .omit) }
            let definition = AgentWorkflowDefinition(name: "Repeat entry", hostID: UUID(), nodes: nodes, edges: zip(nodes, nodes.dropFirst()).map { .init(source: $0.0.id, target: $0.1.id) }, entryNodeID: nodes[0].id, loop: repeating ? .init(finalNodeID: nodes[2].id, entryNodeID: nodes[1].id) : nil)
            var saved: AgentWorkflowDefinition?
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: definition.hostID)
                switch request.operation {
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                case .attachments: response.attachments = []
                case let .save(value, _, _):
                    try AgentWorkflowWire.validate(value)
                    saved = value
                    response.definition = value
                default: Issue.record("Unexpected execution editor request")
                }
                return response
            }
            let host = NSHostingView(rootView: AgentWorkflowEditor(endpoint: endpoint, definition: definition, isNew: false, createAgent: nil))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            try await click("workflow-execution-toggle", in: window)
            try await wait { element("workflow-repeat-from", in: window) != nil }
            let picker = try #require(element("workflow-repeat-from", in: window))
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            let method = try #require(picker.method(for: selector))
            let enabled = unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
            #expect(enabled(picker, selector) == repeating)
            if !repeating {
                try await click("workflow-repeat-rounds", in: window)
                try await wait {
                    guard let current = element("workflow-repeat-from", in: window) else { return false }
                    return enabled(current, selector)
                }
            }
            let current = try #require(element("workflow-repeat-from", in: window))
            #expect(attribute("accessibilityValue", from: current) as? String == (repeating ? "2. Second" : "1. First"))
            try await click("workflow-editor-save", in: window)
            try await wait { saved != nil }
            let value = try #require(saved)
            #expect(value.entryNodeID == nodes[0].id)
            #expect(value.entryNodeID(round: 2) == nodes[repeating ? 1 : 0].id)
            #expect(value.loop?.finalNodeID == nodes[2].id)
            #expect(value.loop?.maximumRounds == 20)
        }

        private func frame(_ object: NSObject) throws -> CGRect {
            let selector = NSSelectorFromString("accessibilityFrame")
            let method = try #require(object.method(for: selector))
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(object, selector)
        }

        @Test("Round 1 #10/#11: Editor ranks Picker using current-workflow partner history and explicit selection, and enforces peer directory lock on Fork picker")
        func editorRanksPickerWithHistoryAndExplicitSelectionAndLocksForkDirectory() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let hostID = UUID()
            let devRole = UUID()
            let revRole = UUID()
            let mainDev = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "rt-1",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%1", conversationID: UUID().uuidString,
                displayName: "ctrlx · main dev", workingDirectory: "/Users/alice/repo",
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            let mainReview = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 2, processRuntimeID: "rt-2",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%2", conversationID: UUID().uuidString,
                displayName: "ctrlx · main review", workingDirectory: "/Users/alice/repo",
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            let relay = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 3, processRuntimeID: "rt-3",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%3", conversationID: UUID().uuidString,
                displayName: "ctrlx · relay", workingDirectory: "/Users/alice/repo",
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )
            let otherWt = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 4, processRuntimeID: "rt-4",
                workspacePane: .init(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%4", conversationID: UUID().uuidString,
                displayName: "ctrlx · wt review", workingDirectory: "/Users/alice/repo/.worktrees/wt",
                capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
            )

            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole, input: .init(text: "Build"))
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole, input: .init(text: "Review"))
            var def = AgentWorkflowDefinition(
                name: "Editor Ranking Flow",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                participants: [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")]
            )
            def.usesRoles = true
            def.bind(mainDev.target, to: devRole)

            // Past completed run of THIS workflow paired mainDev with relay!
            var pastDef = def
            pastDef.bind(relay.target, to: revRole)
            var pastRun = AgentWorkflowRun(
                definition: pastDef,
                instances: [mainDev, relay],
                createdAt: Date().addingTimeInterval(-120),
                authorizationExpiresAt: Date().addingTimeInterval(3_600),
                roomID: UUID(),
                roomName: "CtrlX"
            )
            pastRun.status = .completed

            let launchCatalog = AgentWorkflowLaunchCatalog(
                engines: [.init(id: "codex", name: "Codex", providers: [], supportsFork: true)],
                sessions: []
            )
            let endpoint = AgentWorkflowEndpoint(
                id: "fixture",
                name: "Host",
                connected: { true },
                supported: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog: response.instances = .init(items: [mainDev, mainReview, relay, otherWt], nextOffset: nil)
                case .launchCatalog: response.launchCatalog = launchCatalog
                case .runs: response.runs = .init(items: [.init(pastRun, includingAgents: true)], nextOffset: nil)
                case .runDefinition: response.definition = pastDef
                case .attachments: response.attachments = []
                default: break
                }
                return response
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 960), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowEditor(
                endpoint: endpoint,
                definition: def,
                isNew: false,
                createAgent: nil,
                expandRolesOnOpen: true,
                initialInstances: [mainDev, mainReview, relay, otherWt]
            ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            func rowMidY(_ id: String) -> CGFloat? {
                guard let node = element(id, in: window) else { return nil }
                let rect = (node as? NSAccessibilityElementProtocol)?.accessibilityFrame()
                    ?? (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
                return rect?.midY
            }

            // #10: Opening Reviewer picker ranks same-workflow partner `relay` ABOVE `main review`!
            try await wait("Reviewer agent button appears") {
                element("workflow-role-agent-\(revRole)", in: window) != nil
            }
            try await click("workflow-role-agent-\(revRole)", in: window)
            try await wait("#10: Picker hydrates past run and ranks relay above main review") {
                guard
                    let relayY = rowMidY("workflow-choose-agent-\(relay.id)"),
                    let reviewY = rowMidY("workflow-choose-agent-\(mainReview.id)"),
                    let relayNode = element("workflow-choose-agent-\(relay.id)", in: window) else {
                    return false
                }
                let relayLabel = (attribute("accessibilityLabel", from: relayNode) as? String) ?? ""
                return relayLabel.contains("Recent partner") && relayY > reviewY
            }

            // Manually select `mainReview` -> Tier 1 explicit selection now outranks `relay` upon reopening!
            try await click("workflow-choose-agent-\(mainReview.id)", in: window)
            try await wait("Picker closes after choosing mainReview") { window.sheets.isEmpty }
            try await click("workflow-role-agent-\(revRole)", in: window)
            try await wait("#10: Reopened Picker ranks explicit manual selection mainReview above relay") {
                guard
                    let reviewY = rowMidY("workflow-choose-agent-\(mainReview.id)"),
                    let relayY = rowMidY("workflow-choose-agent-\(relay.id)") else {
                    return false
                }
                return reviewY > relayY
            }
            try await click("workflow-agent-picker-cancel", in: window)
            try await wait("Picker dismissed") { window.sheets.isEmpty }

            // #11: Editor Fork picker enforces directory lock from bound Developer (`/Users/alice/repo`), excluding `wt review`!
            @MainActor
            final class ForkMenuInspector: NSObject {
                var titles: [String] = []
                @objc
                func opened(_ notification: Notification) {
                    guard let menu = notification.object as? NSMenu else { return }
                    titles = menu.items.map(\.title)
                    menu.cancelTracking()
                }
            }
            try await click("workflow-role-autocreate-\(revRole)", in: window)
            try await wait("#11: Editor Auto-create sheet appears") {
                element("workflow-autocreate-mode", in: window) != nil
            }
            let forkModeBtn = try #require(
                element("Fork existing", in: window, attributeName: "accessibilityTitle")
                    ?? element("Fork existing", in: window, attributeName: "accessibilityLabel")
            )
            _ = press(forkModeBtn)
            try await wait("#11: Fork source picker appears in Editor") {
                element("workflow-autocreate-fork-source", in: window) != nil
            }
            let inspector = ForkMenuInspector()
            NotificationCenter.default.addObserver(
                inspector,
                selector: #selector(ForkMenuInspector.opened(_:)),
                name: NSMenu.didBeginTrackingNotification,
                object: nil
            )
            defer { NotificationCenter.default.removeObserver(inspector) }
            try await click("workflow-autocreate-fork-source", in: window)
            try await wait("#11: Editor Fork source menu captured") { !inspector.titles.isEmpty }
            #expect(inspector.titles.contains { $0.contains("main dev") })
            #expect(!inspector.titles.contains { $0.contains("wt review") })
        }
    }
#endif

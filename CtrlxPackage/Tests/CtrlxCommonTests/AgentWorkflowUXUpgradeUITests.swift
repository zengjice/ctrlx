#if os(macOS)
    import AppKit
    import Clocks
    import CtrlxNetworking
    import Dependencies
    import SwiftUI
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor
    @Suite(.serialized)
    struct AgentWorkflowUXUpgradeUITests {
        private func element(_ value: String, in root: Any, attributeName: String = "accessibilityIdentifier") -> NSObject? {
            var visited = Set<ObjectIdentifier>()
            return findElement(value, in: root, attributeName: attributeName, visited: &visited)
        }

        private func findElement(_ value: String, in root: Any, attributeName: String, visited: inout Set<ObjectIdentifier>) -> NSObject? {
            guard let node = root as? NSObject else { return nil }
            guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
            if attribute(attributeName, from: node) as? String == value {
                return node
            }
            if let children = attribute("accessibilityChildren", from: node) as? [Any] {
                for child in children {
                    if let match = findElement(value, in: child, attributeName: attributeName, visited: &visited) {
                        return match
                    }
                }
            }
            if let view = node as? NSView {
                for child in view.subviews {
                    if let match = findElement(value, in: child, attributeName: attributeName, visited: &visited) {
                        return match
                    }
                }
            }
            if let window = node as? NSWindow {
                for sheet in window.sheets {
                    if let match = findElement(value, in: sheet, attributeName: attributeName, visited: &visited) {
                        return match
                    }
                }
            }
            return nil
        }

        private func attribute(_ name: String, from node: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            guard node.responds(to: selector) else { return nil }
            return node.perform(selector)?.takeUnretainedValue()
        }

        private func press(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard node.responds(to: selector), let implementation = node.method(for: selector) else { return false }
            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        private func isEnabled(_ node: NSObject) -> Bool {
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            guard node.responds(to: selector), let implementation = node.method(for: selector) else { return false }
            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
        }

        private func textField(_ id: String, in root: Any) -> NSTextField? {
            AgentWorkflowUITestHelpers.textField(id, in: root)
        }

        private func setTextField(_ id: String, to value: String, in window: NSWindow) async throws {
            try await waitUntil("Text field \(id) visible") { textField(id, in: window) != nil }
            let field = try #require(textField(id, in: window))
            field.stringValue = value
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            try await Task.sleep(for: .milliseconds(50))
        }

        private func containsText(_ text: String, in root: Any) -> Bool {
            var visited = Set<ObjectIdentifier>()
            return findText(text, in: root, visited: &visited)
        }

        private func findText(_ text: String, in root: Any, visited: inout Set<ObjectIdentifier>) -> Bool {
            guard let node = root as? NSObject else { return false }
            guard visited.insert(ObjectIdentifier(node)).inserted else { return false }
            if ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"].contains(where: { (attribute($0, from: node) as? String)?.contains(text) == true }) {
                return true
            }
            if let children = attribute("accessibilityChildren", from: node) as? [Any] {
                if children.contains(where: { findText(text, in: $0, visited: &visited) }) {
                    return true
                }
            }
            if let view = node as? NSView {
                if view.subviews.contains(where: { findText(text, in: $0, visited: &visited) }) {
                    return true
                }
            }
            if let window = node as? NSWindow {
                if window.sheets.contains(where: { findText(text, in: $0, visited: &visited) }) {
                    return true
                }
            }
            return false
        }

        private func waitUntil(_ description: String = "UI condition", _ condition: () -> Bool) async throws {
            for _ in 0..<120 {
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw UIError.timeout(description)
        }

        private func waitForElement(_ identifier: String, in root: NSWindow? = nil, attributeName: String = "accessibilityIdentifier") async throws -> NSObject {
            for _ in 0..<120 {
                if let root {
                    if let found = element(identifier, in: root, attributeName: attributeName) {
                        return found
                    }
                } else {
                    for window in NSApplication.shared.windows where window.isVisible {
                        if let found = element(identifier, in: window, attributeName: attributeName) {
                            return found
                        }
                    }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw UIError.timeout(identifier)
        }

        private enum UIError: Error { case timeout(String) }

        private func makeInstance(hostID: UUID, pid: Int32, name: String, pluginID: String = "codex", readiness: AgentWorkflowReadiness = .ready) -> AgentWorkflowInstance {
            AgentWorkflowInstance(
                hostID: hostID,
                pluginID: pluginID,
                processID: pid,
                processRuntimeID: "runtime-\(pid)",
                workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(pid)",
                conversationID: "conv-\(pid)",
                displayName: name,
                workingDirectory: "/work/\(pid)",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: readiness
            )
        }

        @Test
        func splitViewSelectsDetailFromSidebarAndNewButtonOpensTemplateAndBlankGuide() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Review", content: .init(text: "Check changes"))
            var definition = AgentWorkflowDefinition(name: "Release Review", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.tags = ["ops"]
            var completed = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date().addingTimeInterval(-60), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            completed.status = .completed
            let active = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [.init(definition)], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(completed), .init(active)], nextOffset: nil)
                case .definition: response.definition = definition
                case let .run(id):
                    let selected = id == active.id ? active : completed
                    response.run = .init(selected, currentInstances: [])
                case .runDefinition: response.definition = definition
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                default: break
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            navigation.openHost(route: "local")
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 960, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowsView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navigation,
                usesSplitView: true
            ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Split view renders sidebar and empty detail") {
                element("workflow-split-empty", in: window) != nil
                    && element("workflow-open-run-\(active.id)", in: window) != nil
                    && element("workflow-open-run-\(completed.id)", in: window) != nil
                    && element("workflow-rerun-\(completed.id)", in: window) != nil
            }

            _ = try press(#require(element("workflow-open-run-\(active.id)", in: window)))
            try await waitUntil("Split view shows selected run detail") {
                navigation.path == [.host("local"), .run(route: "local", hostID: hostID, id: active.id)]
                    && element("workflow-run", in: window) != nil
            }

            _ = try press(#require(element("workflow-new-button", in: window)))
            _ = try await waitForElement("workflow-editor-save")
        }

        @Test
        func agentListOffersCreateWithCurrentAgentAndAllWorkflowsEscapeHatch() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let instance = makeInstance(hostID: hostID, pid: 7, name: "Dev Pane")
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .catalog: response.instances = .init(items: [instance], nextOffset: nil)
                default: break
                }
                return response
            }
            var openedAll = false
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 640), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowAgentListView(
                    endpoint: endpoint,
                    pane: instance.workspacePane,
                    navigation: .init(),
                    openAgent: { _ in },
                    createAgent: nil,
                    openAllWorkflows: { openedAll = true }
                )
            }.environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Empty agent list shows create and all workflows buttons") {
                element("workflow-agent-create", in: window) != nil
                    && element("workflow-agent-open-all", in: window) != nil
            }
            _ = try press(#require(element("workflow-agent-open-all", in: window)))
            #expect(openedAll)

            _ = try press(#require(element("workflow-agent-create", in: window)))
            _ = try await waitForElement("workflow-editor-save")
            try await waitUntil("Prebound role is expanded and displays current Agent") {
                window.sheets.contains { containsText("Dev Pane", in: $0) }
            }
        }

        @Test
        func startViewSupportsNewAgentAndDisplaysOccupiedRunStatus() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID()
            let busyAgent = makeInstance(hostID: hostID, pid: 10, name: "Busy Coder", pluginID: "claude-code", readiness: .ready)
            let freeAgent = makeInstance(hostID: hostID, pid: 11, name: "Free Reviewer", pluginID: "codex", readiness: .ready)
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Feature Flow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            definition.bind(busyAgent.target, to: roleID)

            let otherRun = AgentWorkflowRun(definition: definition, instances: [busyAgent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            let occupiedSummary = AgentWorkflowRunSummary(otherRun, includingAgents: true)
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [busyAgent, freeAgent], nextOffset: nil)
                case .runs: response.runs = .init(items: [occupiedSummary], nextOffset: nil)
                default: break
                }
                return response
            }
            let creation = AgentWorkflowAgentCreation(
                hostID: hostID,
                sessions: [],
                agents: [.init(id: "codex", name: "Codex")],
                directorySource: .init(id: "fixture") { _ in throw CancellationError() },
                launch: { _, _ in .init(paneID: "%99", scope: .init(hostID: hostID, serverID: "fixture"), pluginID: "codex") }
            )
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 620, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: definition.id,
                createAgent: { _ in creation },
                initialActiveRuns: [occupiedSummary],
                navigation: .init(),
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [busyAgent, freeAgent])).environment(\.scenePhase, .active))
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Start view exposes New Agent button and occupied status") {
                element("workflow-role-new-agent-\(roleID)", in: window) != nil
                    && containsText("In use", in: window)
            }
            _ = try press(#require(element("workflow-role-agent-\(roleID)", in: window)))
            let freeRow = try await waitForElement("workflow-choose-agent-\(freeAgent.id)")
            #expect(containsText("codex", in: freeRow))
            _ = press(freeRow)
            try await waitUntil("Picker dismissed") { window.sheets.isEmpty }
        }

        @Test
        func runViewCopiesOutputInspectsDiagramStepAndShowsRunAgain() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let instance = makeInstance(hostID: hostID, pid: 21, name: "Developer")
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: instance.id)
            let definition = AgentWorkflowDefinition(name: "Ship Feature", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Build the feature cleanly"))
            var run = AgentWorkflowRun(definition: definition, instances: [instance], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            run.status = .completed
            let callID = UUID()
            var call = AgentWorkflowInvocation(id: callID, nodeID: node.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: instance.id, sources: [], input: .init(text: "Input prompt")), createdAt: Date())
            call.instance = instance
            call.status = .succeeded
            call.result = .init(invocationID: callID, nativeTurnID: "turn-1", text: "Completed feature output", completedAt: Date())
            run.invocations = [call]

            let copied = LockIsolated<[String]>([])
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .run: response.run = .init(run, currentInstances: [instance])
                case .runDefinition,
                     .definition: response.definition = definition
                case .invocations: response.invocations = .init(items: [.init(call)], nextOffset: nil)
                case let .text(_, _, part, _):
                    let content = part == .result ? "Completed feature output" : "Input prompt"
                    response.text = .init(text: content, nextOffset: nil, totalBytes: content.utf8.count)
                case .attachments: response.attachments = []
                case .catalog: response.instances = .init(items: [instance], nextOffset: nil)
                default: break
                }
                return response
            }
            var clipboard = ClipboardClient()
            clipboard.setString = { value in copied.withValue { $0.append(value) } }
            try await withDependencies {
                $0[ClipboardClient.self] = clipboard
                $0.continuousClock = TestClock()
            } operation: {
                let view = NavigationStack {
                    AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: run.id, openAgent: { _ in }, navigation: .init())
                }
                .environment(\.scenePhase, .active)

                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 1_200), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: view)
                window.orderBack(nil)
                defer { window.close() }

                try await waitUntil("Run view shows Run again, Copy output, Copy task, and step output button") {
                    element("workflow-run-again", in: window) != nil
                        && element("workflow-run-copy-output", in: window) != nil
                        && element("workflow-run-copy-task", in: window) != nil
                        && element("workflow-open-agent-\(node.id)", in: window) != nil
                        && element("workflow-step-invocation-\(node.id)", in: window) != nil
                        && element("workflow-diagram-step-\(node.id)", in: window) != nil
                }
                _ = try press(#require(element("workflow-run-copy-output", in: window)))
                try await waitUntil("Output copied") { copied.value.contains("Completed feature output") }

                _ = try press(#require(element("workflow-diagram-step-\(node.id)", in: window)))
                try await waitUntil("Diagram click opens invocation inspection sheet") {
                    window.sheets.contains { containsText("Completed feature output", in: $0) }
                }
            }
        }

        final private class VoiceRecorder: VoiceInputRecognitionSession {
            var result: CheckedContinuation<VoiceRecognitionResult, Never>?
            var cancelled = false
            func start(localeIdentifier: String, canStart: @escaping @MainActor @Sendable () -> Bool, onFailure: @escaping @MainActor @Sendable (String) -> Void, onUpdate: @escaping @MainActor @Sendable (String) -> Void) async throws {
                guard canStart() else { throw VoiceInputStartError.targetChanged }
                onUpdate("voice draft")
            }

            func finish(onStage: (VoiceInputStage) -> Void) async throws -> VoiceRecognitionResult {
                await withCheckedContinuation { result = $0 }
            }

            func cancel() async {
                cancelled = true
            }
        }

        @Observable
        final class TaskDraftBox {
            var text = "Initial"
        }

        @Test
        func taskInputDeliversVoiceTranscriptAndCancelsOnManualEdit() async throws {
            guard #available(macOS 26.0, *) else { return }
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let first = VoiceRecorder()
            let second = VoiceRecorder()
            var queue = [first, second]
            let box = TaskDraftBox()
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[VoiceInputAuthorization.self] = .init(speech: { .authorized }, microphone: { true })
            } operation: {
                let voice = VoiceInputController(
                    ownership: .init(),
                    makeSession: { _, _ in queue.removeFirst() },
                    correct: { result, _, _, _, _ in .init(text: result.bestAvailableTranscript, outcome: .accepted) }
                )
                @MainActor
                struct Harness: View {
                    @Bindable var box: TaskDraftBox
                    let voice: VoiceInputController
                    var body: some View {
                        AgentWorkflowTaskInput(
                            title: "Task",
                            text: $box.text,
                            ids: [],
                            attachments: [:],
                            add: { },
                            photos: { },
                            canAddPhotos: false,
                            receive: { _ in },
                            remove: { _ in },
                            progress: nil,
                            error: nil,
                            voice: voice
                        )
                        .padding()
                    }
                }
                let hosting = NSHostingView(rootView: Harness(box: box, voice: voice).environment(\.scenePhase, .active))
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 520, height: 320), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                window.orderBack(nil)
                defer { window.close() }

                try await waitUntil("Voice button visible") { element("workflow-task-voice-input", in: window) != nil }
                _ = try press(#require(element("workflow-task-voice-input", in: window)))
                try await waitUntil("Recording active") { voice.phase == .recording }
                _ = try press(#require(element("workflow-task-voice-input", in: window)))
                try await waitUntil("Finalizing") { first.result != nil }
                first.result?.resume(returning: .init(primaryTranscript: "ship it"))
                first.result = nil
                try await waitUntil("Transcript appended") { box.text == "Initial ship it" && voice.phase == .idle }

                // Manual edit during recording cancels active dictation.
                _ = try press(#require(element("workflow-task-voice-input", in: window)))
                try await waitUntil("Second recording active") { voice.phase == .recording }
                box.text = "Manually edited"
                try await waitUntil("Manual edit cancels voice") { voice.phase == .idle && second.cancelled }
            }
        }

        @Observable
        final class VisibilityTaskDraftBox {
            var text = "Initial"
            var isVisible = true
            var workspaceVisible = true
        }

        @Test
        func taskInputCancelsVoiceAndRejectsLateTranscriptWhenHidden() async throws {
            guard #available(macOS 26, *) else { return }
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let duringRecording = VoiceRecorder()
            let duringFinalizing = VoiceRecorder()
            let duringCorrection = VoiceRecorder()
            let afterReappear = VoiceRecorder()
            var queue = [duringRecording, duringFinalizing, duringCorrection, afterReappear]
            let ownership = VoiceInputRecordingOwnership()
            let box = VisibilityTaskDraftBox()
            var hideDuringCorrection = false

            func canAcquireMicrophone() -> Bool {
                guard let lease = ownership.acquire() else { return false }
                ownership.release(lease)
                return true
            }

            func isAXEnabled(_ object: NSObject?) -> Bool {
                let selector = NSSelectorFromString("isAccessibilityEnabled")
                guard let object, let method = object.method(for: selector) else { return false }
                return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
            }

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[VoiceInputAuthorization.self] = .init(speech: { .authorized }, microphone: { true })
            } operation: {
                let voice = VoiceInputController(
                    ownership: ownership,
                    makeSession: { _, _ in queue.removeFirst() },
                    correct: { result, _, _, _, _ in
                        if hideDuringCorrection {
                            hideDuringCorrection = false
                            box.isVisible = false
                        }
                        return .init(text: result.bestAvailableTranscript, outcome: .accepted)
                    }
                )
                @MainActor
                struct Harness: View {
                    @Bindable var box: VisibilityTaskDraftBox
                    let voice: VoiceInputController
                    var body: some View {
                        AgentWorkflowTaskInput(
                            title: "Task",
                            text: $box.text,
                            ids: [],
                            attachments: [:],
                            add: { },
                            photos: { },
                            canAddPhotos: false,
                            receive: { _ in },
                            remove: { _ in },
                            progress: nil,
                            error: nil,
                            voice: voice,
                            isVisible: box.isVisible
                        )
                        .padding()
                        .environment(\.isWorkflowWorkspaceVisible, box.workspaceVisible)
                    }
                }
                let hosting = NSHostingView(rootView: Harness(box: box, voice: voice).environment(\.scenePhase, .active))
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 520, height: 320), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                window.orderBack(nil)
                defer { window.close() }

                // 1. Workspace becomes hidden (floating panel suspended behind parent sheet / Editor sheet / iOS tab switch)
                // while scenePhase remains .active -> cancels active recording, keeps draft unchanged, releases mic lease.
                try await waitUntil("Voice button visible") { element("workflow-task-voice-input", in: window) != nil }
                _ = try press(#require(element("workflow-task-voice-input", in: window)))
                try await waitUntil("Recording active") { voice.phase == .recording }
                #expect(!canAcquireMicrophone())

                box.workspaceVisible = false
                try await waitUntil("Workspace hidden cancels recording and releases microphone") {
                    voice.phase == .idle && duringRecording.cancelled && canAcquireMicrophone()
                }
                #expect(box.text == "Initial")

                // Starting voice while hidden is blocked.
                let sessionsBeforeHiddenPress = queue.count
                _ = try press(#require(element("workflow-task-voice-input", in: window)))
                try await Task.sleep(for: .milliseconds(40))
                #expect(voice.phase == .idle)
                #expect(queue.count == sessionsBeforeHiddenPress)

                // 2. Explicit isVisible -> false during finalizing cancels and rejects late recognition result.
                box.workspaceVisible = true
                try await waitUntil("Voice button re-enabled after workspace returns") {
                    isAXEnabled(element("workflow-task-voice-input", in: window))
                }
                _ = try press(#require(element("workflow-task-voice-input", in: window)))
                try await waitUntil("Second recording active") { voice.phase == .recording }
                _ = try press(#require(element("workflow-task-voice-input", in: window)))
                try await waitUntil("Second recording finalizing") { duringFinalizing.result != nil }

                box.isVisible = false
                try await waitUntil("Hiding cancels finalizing phase") { voice.phase == .idle }
                duringFinalizing.result?.resume(returning: .init(primaryTranscript: "stale hidden transcript"))
                duringFinalizing.result = nil
                try await waitUntil("Cancelled finalizing session releases microphone") {
                    duringFinalizing.cancelled && canAcquireMicrophone()
                }
                try await Task.sleep(for: .milliseconds(40))
                #expect(box.text == "Initial")

                // 3. Late completed transcript arriving concurrently with visibility becoming false is blocked by deliverVoiceTranscript.
                box.isVisible = true
                try await waitUntil("Voice button re-enabled for correction delivery race") {
                    isAXEnabled(element("workflow-task-voice-input", in: window))
                }
                _ = try press(#require(element("workflow-task-voice-input", in: window)))
                try await waitUntil("Third recording active") { voice.phase == .recording }
                hideDuringCorrection = true
                _ = try press(#require(element("workflow-task-voice-input", in: window)))
                try await waitUntil("Third recording finalizing") { duringCorrection.result != nil }
                duringCorrection.result?.resume(returning: .init(primaryTranscript: "late corrected transcript"))
                duringCorrection.result = nil
                try await waitUntil("Late delivery settles idle and releases microphone") {
                    voice.phase == .idle && voice.completedTranscript == nil && canAcquireMicrophone()
                }
                try await Task.sleep(for: .milliseconds(40))
                #expect(box.text == "Initial")

                // 4. Preserved path: becoming visible again allows normal dictation delivery.
                box.isVisible = true
                try await waitUntil("Voice button enabled again") {
                    isAXEnabled(element("workflow-task-voice-input", in: window))
                }
                _ = try press(#require(element("workflow-task-voice-input", in: window)))
                try await waitUntil("Fourth recording active") { voice.phase == .recording }
                _ = try press(#require(element("workflow-task-voice-input", in: window)))
                try await waitUntil("Fourth recording finalizing") { afterReappear.result != nil }
                afterReappear.result?.resume(returning: .init(primaryTranscript: "recovered"))
                afterReappear.result = nil
                try await waitUntil("Recovered dictation appended") {
                    box.text == "Initial recovered" && voice.phase == .idle && canAcquireMicrophone()
                }
            }
        }

        @Test(arguments: ["discover", "manual-rebind"])
        func startViewBlocksInitialStartDuringNewAgentAndManualChangeCancelsAutoBind(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID()
            let original = makeInstance(hostID: hostID, pid: 1, name: "Original Agent")
            let other = makeInstance(hostID: hostID, pid: 2, name: "Other Agent")
            let newlyCreated = makeInstance(hostID: hostID, pid: 3, name: "Newly Created Agent")
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Role Switch Guard", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            definition.bind(original.target, to: roleID)

            var catalog: [AgentWorkflowInstance] = [original, other]
            var submittedBindings: [UUID: AgentWorkflowTarget]?
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: catalog, nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case let .start(_, _, id, expires, _, bindings, _, _, _, _, _, _, _):
                    submittedBindings = bindings
                    response.run = .init(.init(id: id, definition: definition, instances: [newlyCreated], createdAt: Date(), authorizationExpiresAt: expires), currentInstances: catalog)
                default: break
                }
                return response
            }
            let creation = AgentWorkflowAgentCreation(
                hostID: hostID,
                sessions: [],
                agents: [.init(id: "codex", name: "Codex")],
                directorySource: .init(id: "fixture") { _ in throw CancellationError() },
                launch: { _, _ in
                    .init(paneID: newlyCreated.paneID, scope: .init(hostID: hostID, serverID: newlyCreated.workspacePane.serverID), pluginID: newlyCreated.pluginID)
                }
            )
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: definition.id,
                createAgent: { _ in creation },
                navigation: .init(),
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [original, other, newlyCreated])).environment(\.scenePhase, .active))
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("New Agent button visible") { element("workflow-role-new-agent-\(roleID)", in: window) != nil }
            _ = try press(#require(element("workflow-role-new-agent-\(roleID)", in: window)))
            try await waitUntil("Launch sheet rendered") {
                element("Start Codex", in: window, attributeName: "accessibilityLabel") != nil
            }
            _ = try press(#require(element("Start Codex", in: window, attributeName: "accessibilityLabel")))
            try await waitUntil("Awaiting new Agent banner visible and Start disabled") {
                element("workflow-start-awaiting-new-agent", in: window) != nil
                    && element("workflow-start-confirm", in: window).map { !isEnabled($0) } == true
            }
            #expect(submittedBindings == nil)

            if mode == "manual-rebind" {
                _ = try press(#require(element("workflow-role-agent-\(roleID)", in: window)))
                let chooseOther = try await waitForElement("workflow-choose-agent-\(other.id)")
                _ = press(chooseOther)
                try await waitUntil("Manual choice cancels awaiting state and re-enables Start") {
                    window.sheets.isEmpty
                        && element("workflow-start-awaiting-new-agent", in: window) == nil
                        && element("workflow-start-confirm", in: window).map(isEnabled) == true
                }
                // Late discovery of newlyCreated must NOT overwrite the manually chosen agent.
                catalog.append(newlyCreated)
                try await Task.sleep(for: .milliseconds(100))
                _ = try press(#require(element("workflow-start-confirm", in: window)))
                try await waitUntil("Start submitted manually selected agent") { submittedBindings != nil }
                #expect(submittedBindings == [roleID: other.target])
            } else {
                catalog.append(newlyCreated)
                try await waitUntil("Discovery binds new Agent and enables Start") {
                    element("workflow-start-awaiting-new-agent", in: window) == nil
                        && element("workflow-start-confirm", in: window).map(isEnabled) == true
                }
                _ = try press(#require(element("workflow-start-confirm", in: window)))
                try await waitUntil("Start submitted newly discovered agent") { submittedBindings != nil }
                #expect(submittedBindings == [roleID: newlyCreated.target])
            }
        }

        @Test
        func editorManualRoleRebindCancelsPendingNewAgentAutoBind() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID()
            let original = makeInstance(hostID: hostID, pid: 11, name: "Original")
            let other = makeInstance(hostID: hostID, pid: 12, name: "Chosen Manually")
            let newlyCreated = makeInstance(hostID: hostID, pid: 13, name: "Late New Agent")
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Editor Rebind", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            definition.bind(original.target, to: roleID)

            var catalog: [AgentWorkflowInstance] = [original, other]
            var saved: AgentWorkflowDefinition?
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog: response.instances = .init(items: catalog, nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case let .save(draft, _, _):
                    saved = draft
                    response.definition = draft
                default: break
                }
                return response
            }
            let creation = AgentWorkflowAgentCreation(
                hostID: hostID,
                sessions: [],
                agents: [.init(id: "codex", name: "Codex")],
                directorySource: .init(id: "fixture") { _ in throw CancellationError() },
                launch: { _, _ in
                    .init(paneID: newlyCreated.paneID, scope: .init(hostID: hostID, serverID: newlyCreated.workspacePane.serverID), pluginID: newlyCreated.pluginID)
                }
            )
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 760), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowEditor(
                endpoint: endpoint,
                definition: definition,
                isNew: false,
                createAgent: { _ in creation },
                expandRolesOnOpen: true
            ).environment(\.scenePhase, .active))
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Editor role new-agent button visible") { element("workflow-role-new-agent-\(roleID)", in: window) != nil }
            _ = try press(#require(element("workflow-role-new-agent-\(roleID)", in: window)))
            try await waitUntil("Editor launch sheet rendered") {
                element("Start Codex", in: window, attributeName: "accessibilityLabel") != nil
            }
            _ = try press(#require(element("Start Codex", in: window, attributeName: "accessibilityLabel")))
            try await waitUntil("Creation sheet dismissed") { window.sheets.isEmpty }

            _ = try press(#require(element("workflow-role-agent-\(roleID)", in: window)))
            let chooseOther = try await waitForElement("workflow-choose-agent-\(other.id)")
            _ = press(chooseOther)
            try await waitUntil("Picker dismissed") { window.sheets.isEmpty }

            catalog.append(newlyCreated)
            try await Task.sleep(for: .milliseconds(100))
            _ = try press(#require(element("workflow-editor-save", in: window)))
            try await waitUntil("Editor saved") { saved != nil }
            #expect(saved?.agentTargets?[roleID] == other.target)
        }

        @Test(arguments: ["history-rerun", "run-detail-delayed-and-retry", "normal-start"])
        func rerunAlwaysSubmitsFrozenRunTaskAndNormalStartKeepsConfigDefault(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Review", content: .init(text: "Step"))
            let savedDefinition = AgentWorkflowDefinition(name: "Reusable", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "SAVED_DEFAULT"))
            let frozenAttachment = AgentWorkflowAttachment(name: "frozen.png", mediaType: "image/png", byteCount: 32, sha256: String(repeating: "f", count: 64))
            var frozenDefinition = savedDefinition
            frozenDefinition.initialInput = .init(text: "LAST_RUN_TASK", attachmentIDs: [frozenAttachment.id])
            var completed = AgentWorkflowRun(definition: frozenDefinition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            completed.status = .completed

            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            var completedRunDefinitionReads = 0
            var startedInput: AgentWorkflowInput?
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [.init(savedDefinition)], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(completed)], nextOffset: nil)
                case .definition: response.definition = savedDefinition
                case .run: response.run = .init(completed, currentInstances: [])
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case let .runDefinition(runID):
                    if runID == completed.id {
                        completedRunDefinitionReads += 1
                        if mode == "run-detail-delayed-and-retry" {
                            if completedRunDefinitionReads == 1 {
                                for await _ in gate.stream { }
                            } else if completedRunDefinitionReads == 2 {
                                throw AgentWorkflowError("Temporary frozen task error")
                            }
                        }
                    }
                    response.definition = frozenDefinition
                case let .attachments(ids):
                    response.attachments = ids.contains(frozenAttachment.id) ? [frozenAttachment] : []
                case let .start(_, _, id, expires, input, _, _, _, _, _, _, _, _):
                    startedInput = input
                    response.run = .init(.init(id: id, definition: savedDefinition, instances: [], createdAt: Date(), authorizationExpiresAt: expires), currentInstances: [])
                default: break
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            let root: AnyView
            if mode == "run-detail-delayed-and-retry" {
                navigation.path = [.host("local"), .run(route: "local", hostID: hostID, id: completed.id)]
                root = AnyView(NavigationStack {
                    AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: completed.id, openAgent: { _ in }, navigation: navigation)
                })
            } else {
                navigation.path = [.host("local")]
                root = AnyView(AgentWorkflowsView(endpoints: { [endpoint] }, openAgent: { _, _ in }, navigation: navigation, usesSplitView: true))
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 920, height: 760), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: root.environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID)).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            if mode == "history-rerun" {
                try await waitUntil("History rerun visible") { element("workflow-rerun-\(completed.id)", in: window) != nil }
                _ = try press(#require(element("workflow-rerun-\(completed.id)", in: window)))
                let confirm = try await waitForElement("workflow-start-confirm")
                try await waitUntil("Rerun ready") { isEnabled(confirm) }
                _ = press(confirm)
                try await waitUntil("Rerun submitted") { startedInput != nil }
                #expect(startedInput == .init(text: "LAST_RUN_TASK", attachmentIDs: [frozenAttachment.id]))
                #expect(navigation.path.count == 2)
                if case let .run(route, _, id) = navigation.path.last {
                    #expect(route == "local" && id != completed.id)
                } else {
                    Issue.record("Split sidebar rerun must navigate to the new run")
                }
            } else if mode == "run-detail-delayed-and-retry" {
                try await waitUntil("Run again button visible before runDefinition finishes") {
                    element("workflow-run-again", in: window) != nil && completedRunDefinitionReads == 1
                }
                _ = try press(#require(element("workflow-run-again", in: window)))
                let retry = try await waitForElement("workflow-start-retry-load")
                let confirm = try await waitForElement("workflow-start-confirm")
                #expect(!isEnabled(confirm), "Failed frozen task load must block Start instead of falling back to default")
                _ = press(retry)
                try await waitUntil("Retry loads frozen task and enables Start") { isEnabled(confirm) }
                _ = press(confirm)
                try await waitUntil("Run again submitted") { startedInput != nil }
                #expect(startedInput == .init(text: "LAST_RUN_TASK", attachmentIDs: [frozenAttachment.id]))
            } else {
                try await waitUntil("Quick start visible") { element("workflow-quick-start-\(savedDefinition.id)", in: window) != nil }
                _ = try press(#require(element("workflow-quick-start-\(savedDefinition.id)", in: window)))
                let confirm = try await waitForElement("workflow-start-confirm")
                try await waitUntil("Normal start enabled") { isEnabled(confirm) }
                #expect(completedRunDefinitionReads == 0)
                _ = press(confirm)
                try await waitUntil("Normal start submitted") { startedInput != nil }
                #expect(startedInput == .init(text: "SAVED_DEFAULT"))
                #expect(completedRunDefinitionReads == 0)
            }
        }

        @Test(arguments: ["configuration", "run"], [false, true])
        func splitViewDelayedDeletionOnlyClearsWhenDeletedItemRemainsSelected(kind: String, switchBeforeComplete: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Brief", content: .init(text: "Task"))
            let definition = AgentWorkflowDefinition(name: "Deletable", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            var deletedRun = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date().addingTimeInterval(-60), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            deletedRun.status = .completed
            let otherRun = AgentWorkflowRun(definition: definition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))

            var deleteContinuation: CheckedContinuation<Void, Never>?
            defer { deleteContinuation?.resume() }
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [.init(definition)], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(otherRun), .init(deletedRun)], nextOffset: nil)
                case .definition: response.definition = definition
                case let .run(id):
                    let selected = id == otherRun.id ? otherRun : deletedRun
                    response.run = .init(selected, currentInstances: [])
                case .runDefinition: response.definition = definition
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                case .deleteDefinition,
                     .deleteRun:
                    await withCheckedContinuation { deleteContinuation = $0 }
                default: break
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            let targetDestination: AgentWorkflowNavigation.Destination = kind == "configuration"
                ? .configuration(route: "local", hostID: hostID, id: definition.id)
                : .run(route: "local", hostID: hostID, id: deletedRun.id)
            navigation.path = [.host("local"), targetDestination]

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 960, height: 1_200), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowsView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navigation,
                usesSplitView: true
            ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let buttonTitle = kind == "configuration" ? "Delete configuration" : "Delete run"
            try await waitUntil("Delete button rendered in detail") {
                element(buttonTitle, in: window, attributeName: "accessibilityLabel") != nil
            }
            _ = try press(#require(element(buttonTitle, in: window, attributeName: "accessibilityLabel")))
            let confirm = try await waitUntilDialogButton(title: buttonTitle)
            _ = press(confirm)
            try await waitUntil("Delete request in flight") { deleteContinuation != nil }

            let switchedDestination = AgentWorkflowNavigation.Destination.run(route: "local", hostID: hostID, id: otherRun.id)
            if switchBeforeComplete {
                navigation.path = [.host("local"), switchedDestination]
            }
            deleteContinuation?.resume()
            deleteContinuation = nil

            if switchBeforeComplete {
                try await Task.sleep(for: .milliseconds(150))
                #expect(navigation.path == [.host("local"), switchedDestination])
            } else {
                try await waitUntil("Detail cleared to host") { navigation.path == [.host("local")] }
            }
        }

        private func waitUntilDialogButton(title: String) async throws -> NSObject {
            for _ in 0..<120 {
                for window in NSApplication.shared.windows where window.isVisible {
                    for sheet in window.sheets {
                        if
                            let button = element(title, in: sheet, attributeName: "accessibilityTitle")
                            ?? element(title, in: sheet, attributeName: "accessibilityLabel") {
                            return button
                        }
                    }
                    if
                        window.isSheet, let button = element(title, in: window, attributeName: "accessibilityTitle")
                        ?? element(title, in: window, attributeName: "accessibilityLabel") {
                        return button
                    }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw UIError.timeout("dialog button \(title)")
        }

        @Test(arguments: ["occupied-then-released", "runs-error", "legacy-host"])
        func startViewFetchesOccupancyIndependentlyAndAvoidsFalseReady(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID()
            let agent = makeInstance(hostID: hostID, pid: 31, name: "Shared Agent", pluginID: "codex", readiness: .ready)
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Occupancy Check", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            definition.bind(agent.target, to: roleID)

            var pausedRun = AgentWorkflowRun(definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            pausedRun.status = .paused
            var activeSummaries: [AgentWorkflowRunSummary] = [
                AgentWorkflowRunSummary(pausedRun, includingAgents: mode != "legacy-host"),
            ]
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs:
                    if mode == "runs-error" {
                        throw AgentWorkflowError("Runs unavailable")
                    }
                    response.runs = .init(items: activeSummaries, nextOffset: nil)
                default: break
                }
                return response
            }
            // Note: opened directly with NO initialActiveRuns (matching Configuration detail and Run detail).
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 700), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: definition.id,
                navigation: .init(),
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active))
            window.orderBack(nil)
            defer { window.close() }

            func roleStatusText(in root: Any) -> String? {
                guard let pill = element("workflow-role-status-\(roleID)", in: root) else { return nil }
                return (attribute("accessibilityValue", from: pill) as? String)
                    ?? (attribute("accessibilityLabel", from: pill) as? String)
            }

            if mode == "occupied-then-released" {
                try await waitUntil("Occupied agent shows In use without pre-supplied runs") {
                    roleStatusText(in: window)?.contains("In use") == true
                }
                #expect(roleStatusText(in: window) == "In use · Paused")

                // Release the paused run and refresh via the Agent Picker.
                pausedRun.status = .ended
                activeSummaries = [AgentWorkflowRunSummary(pausedRun, includingAgents: true)]
                _ = try press(#require(element("workflow-role-agent-\(roleID)", in: window)))
                try await waitUntil("Refreshed picker confirms Ready after run ends") {
                    guard
                        let sheet = window.sheets.first,
                        let row = element("workflow-choose-agent-\(agent.id)", in: sheet),
                        let label = attribute("accessibilityLabel", from: row) as? String else { return false }
                    return label.contains("Ready") && !label.contains("In use")
                }
                try await waitUntil("Role pill updates to Ready after refresh") {
                    roleStatusText(in: window) == "Ready"
                }
            } else {
                try await waitUntil("Unknown occupancy avoids false Ready") {
                    roleStatusText(in: window) == "Status unverified"
                }
            }
        }

        @Test(arguments: ["config-edit", "config-start", "run-again"])
        func configurationAndRunDetailsReflectPausedOccupancy(entry: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), roleID = UUID()
            let agent = makeInstance(hostID: hostID, pid: 41, name: "Busy Agent", pluginID: "codex", readiness: .ready)
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: roleID)
            var definition = AgentWorkflowDefinition(name: "Detail Occupancy", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
            definition.participants = [.init(agentInstanceID: roleID, name: "Developer")]
            definition.usesRoles = true
            definition.bind(agent.target, to: roleID)

            var pausedRun = AgentWorkflowRun(definition: definition, instances: [agent], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            pausedRun.status = .paused
            var completedRun = AgentWorkflowRun(definition: definition, instances: [agent], createdAt: Date().addingTimeInterval(-60), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            completedRun.status = .completed

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = definition
                case .run: response.run = .init(completedRun, currentInstances: [agent])
                case .runDefinition: response.definition = definition
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case .catalog: response.instances = .init(items: [agent], nextOffset: nil)
                case .runs: response.runs = .init(items: [AgentWorkflowRunSummary(pausedRun, includingAgents: true)], nextOffset: nil)
                case .attachments: response.attachments = []
                default: break
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            let root: AnyView = entry == "run-again"
                ? AnyView(NavigationStack {
                    AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: completedRun.id, openAgent: { _ in }, navigation: navigation)
                })
                : AnyView(NavigationStack {
                    AgentWorkflowConfigurationView(endpoint: endpoint, hostID: hostID, definitionID: definition.id, openAgent: { _ in }, createAgent: nil, navigation: navigation)
                })
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: root.environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [agent])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            if entry == "config-edit" {
                try await waitUntil("Edit button visible") { element("workflow-edit-configuration", in: window) != nil }
                _ = try press(#require(element("workflow-edit-configuration", in: window)))
                let toggle = try await waitForElement("workflow-agents-toggle")
                _ = press(toggle)
            } else if entry == "config-start" {
                try await waitUntil("Start workflow button visible") {
                    element("Start workflow…", in: window, attributeName: "accessibilityLabel") != nil
                }
                _ = try press(#require(element("Start workflow…", in: window, attributeName: "accessibilityLabel")))
            } else {
                try await waitUntil("Run again button visible") { element("workflow-run-again", in: window) != nil }
                _ = try press(#require(element("workflow-run-again", in: window)))
            }

            try await waitUntil("Opened sheet shows In use · Paused instead of Ready") {
                guard
                    let pill = element("workflow-role-status-\(roleID)", in: window),
                    let value = (attribute("accessibilityValue", from: pill) as? String)
                    ?? (attribute("accessibilityLabel", from: pill) as? String) else { return false }
                return value == "In use · Paused"
            }
        }

        @Test(arguments: ["discover", "manual-rebind", "cancel"])
        func preboundEditorBlocksSaveAndRunDuringNewAgentDiscovery(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let original = makeInstance(hostID: hostID, pid: 50, name: "Original Agent", pluginID: "codex")
            let other = makeInstance(hostID: hostID, pid: 51, name: "Manual Agent", pluginID: "codex")
            let created = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 52,
                processRuntimeID: "runtime-52",
                workspacePane: .init(serverID: "created-server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%52",
                conversationID: "conv-52",
                displayName: "New Agent",
                workingDirectory: "/new-repo",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )

            var includeNewAgent = false
            var savedDefinition: AgentWorkflowDefinition?
            var saveCount = 0
            var startedBindings: [UUID: AgentWorkflowTarget]?
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    response.definitions = .init(items: savedDefinition.map { [.init($0)] } ?? [], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .catalog:
                    response.instances = .init(items: includeNewAgent ? [original, other, created] : [original, other], nextOffset: nil)
                case .attachments:
                    response.attachments = []
                case let .save(draft, _, _):
                    saveCount += 1
                    var persisted = draft
                    persisted.revision = 1
                    savedDefinition = persisted
                    response.definition = persisted
                case .definition:
                    response.definition = savedDefinition
                case let .start(_, _, id, expires, _, bindings, _, _, _, _, _, _, _):
                    startedBindings = bindings
                    let effective = try #require(savedDefinition)
                    response.run = .init(.init(id: id, definition: effective, instances: [], createdAt: Date(), authorizationExpiresAt: expires), currentInstances: [])
                default: break
                }
                return response
            }
            let creation = AgentWorkflowAgentCreation(
                hostID: hostID,
                sessions: [],
                agents: [.init(id: "codex", name: "Codex")],
                directorySource: .init(id: "local") { _ in throw CancellationError() }
            ) { _, _ in
                .init(paneID: created.paneID, scope: .init(hostID: hostID, serverID: created.workspacePane.serverID), pluginID: created.pluginID)
            }
            let navigation = AgentWorkflowNavigation()
            navigation.open(for: original.workspacePane, route: "local")
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowAgentListView(
                    endpoint: endpoint,
                    pane: original.workspacePane,
                    navigation: navigation,
                    openAgent: { _ in },
                    createAgent: { _ in creation }
                )
            }.environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [original, other, created])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let createButton = try await waitForElement("workflow-agent-create", in: window)
            _ = press(createButton)
            let addStepButton = try await waitForElement("workflow-add-agent-step", in: window)
            _ = press(addStepButton)
            let roleChoice = try await waitUntilElementWithPrefix("workflow-choose-role-", in: window)
            _ = press(roleChoice)
            let initialSaveAndRun = try await waitForElement("workflow-save-and-run", in: window)
            #expect(!isEnabled(initialSaveAndRun), "New blank workflow must require a name before saving")
            try await setTextField("workflow-name-field", to: "Code review wait", in: window)
            try await waitUntil("Save and run unlocks once workflow name is filled") { isEnabled(initialSaveAndRun) }

            // Find the single prebound role's "New Agent…" button inside the editor sheet.
            let newAgentButton = try await waitUntilElementWithPrefix("workflow-role-new-agent-", in: window)
            let roleIDString = try #require((attribute("accessibilityIdentifier", from: newAgentButton) as? String)?.replacingOccurrences(of: "workflow-role-new-agent-", with: ""))
            let roleID = try #require(UUID(uuidString: roleIDString))
            _ = press(newAgentButton)

            let startCodex = try await waitForElement("Start Codex", in: window, attributeName: "accessibilityLabel")
            _ = press(startCodex)

            _ = try await waitForElement("workflow-editor-awaiting-new-agent", in: window)
            let saveButton = try await waitForElement("workflow-editor-save", in: window)
            let saveAndRun = try await waitForElement("workflow-save-and-run", in: window)
            #expect(!isEnabled(saveButton), "Save must be disabled while awaiting newly created Agent discovery")
            #expect(!isEnabled(saveAndRun), "Save and run must be disabled while awaiting newly created Agent discovery")
            _ = press(saveAndRun)
            try await Task.sleep(for: .milliseconds(120))
            #expect(saveCount == 0 && startedBindings == nil)

            // Collapsing Roles must keep the waiting notice and cancel button reachable.
            let rolesToggle = try await waitForElement("workflow-agents-toggle", in: window)
            _ = press(rolesToggle)
            try await waitUntil("Waiting notice remains visible with Roles collapsed") {
                element("workflow-editor-awaiting-new-agent", in: window) != nil
                    && element("workflow-editor-cancel-new-agent", in: window) != nil
            }
            #expect(try !isEnabled(await waitForElement("workflow-save-and-run", in: window)))

            if mode == "discover" {
                includeNewAgent = true
                try await waitUntil("Save and run unlocks once new Agent is discovered") {
                    element("workflow-save-and-run", in: window).map(isEnabled) ?? false
                }
            } else if mode == "manual-rebind" {
                _ = try press(await waitForElement("workflow-agents-toggle", in: window))
                let changeAgent = try await waitForElement("workflow-role-agent-\(roleID)", in: window)
                _ = press(changeAgent)
                let chooseOther = try await waitForElement("workflow-choose-agent-\(other.id)", in: window)
                _ = press(chooseOther)
                try await waitUntil("Manual rebind clears waiting notice") {
                    element("workflow-editor-awaiting-new-agent", in: window) == nil
                }
                includeNewAgent = true
                try await Task.sleep(for: .milliseconds(250))
            } else {
                let cancelNewAgent = try await waitForElement("workflow-editor-cancel-new-agent", in: window)
                _ = press(cancelNewAgent)
                try await waitUntil("Cancelling wait unlocks Save and run") {
                    element("workflow-save-and-run", in: window).map(isEnabled) ?? false
                }
            }

            let readySaveAndRun = try await waitForElement("workflow-save-and-run", in: window)
            try await waitUntil("Save and run enabled") { isEnabled(readySaveAndRun) }
            _ = press(readySaveAndRun)

            let startConfirm = try await waitForElement("workflow-start-confirm", in: window)
            try await waitUntil("Start confirmation enabled") { isEnabled(startConfirm) }
            _ = press(startConfirm)
            try await waitUntil("Workflow started") { startedBindings != nil }

            let expectedTarget: AgentWorkflowTarget = switch mode {
            case "discover": created.target
            case "manual-rebind": other.target
            default: original.target
            }
            #expect(savedDefinition?.agentTargets?[roleID] == expectedTarget)
            #expect(startedBindings?[roleID] == expectedTarget)
        }

        private func waitUntilElementWithPrefix(_ prefix: String, in root: NSWindow) async throws -> NSObject {
            for _ in 0..<120 {
                var visited = Set<ObjectIdentifier>()
                if let found = findElementWithPrefix(prefix, in: root, visited: &visited) {
                    return found
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw UIError.timeout("prefix \(prefix)")
        }

        private func findElementWithPrefix(_ prefix: String, in root: Any, visited: inout Set<ObjectIdentifier>) -> NSObject? {
            guard let node = root as? NSObject else { return nil }
            guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
            if let id = attribute("accessibilityIdentifier", from: node) as? String, id.hasPrefix(prefix) {
                return node
            }
            if let children = attribute("accessibilityChildren", from: node) as? [Any] {
                for child in children {
                    if let match = findElementWithPrefix(prefix, in: child, visited: &visited) {
                        return match
                    }
                }
            }
            if let view = node as? NSView {
                for child in view.subviews {
                    if let match = findElementWithPrefix(prefix, in: child, visited: &visited) {
                        return match
                    }
                }
            }
            if let window = node as? NSWindow {
                for sheet in window.sheets {
                    if let match = findElementWithPrefix(prefix, in: sheet, visited: &visited) {
                        return match
                    }
                }
            }
            return nil
        }

        @Test(arguments: ["matching", "changed"])
        func agentPanelSaveAndRunEnforcesSavedRevision(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let original = makeInstance(hostID: hostID, pid: 60, name: "Original Agent", pluginID: "codex")
            let competing = makeInstance(hostID: hostID, pid: 61, name: "Other Agent", pluginID: "codex")
            var savedDefinition: AgentWorkflowDefinition?
            var startedRevision: Int?
            var startCount = 0

            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    response.definitions = .init(items: savedDefinition.map { [.init($0)] } ?? [], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [], nextOffset: nil)
                case .catalog:
                    response.instances = .init(items: [original, competing], nextOffset: nil)
                case .attachments:
                    response.attachments = []
                case let .save(draft, _, _):
                    var persisted = draft
                    persisted.revision = 1
                    savedDefinition = persisted
                    response.definition = persisted
                case .definition:
                    if var latest = savedDefinition {
                        if mode == "changed" {
                            latest.revision = 2
                            if let roleID = latest.agents.first?.id {
                                latest.bind(competing.target, to: roleID)
                            }
                        }
                        response.definition = latest
                    }
                case let .start(_, revision, id, expires, _, _, _, _, _, _, _, _, _):
                    startCount += 1
                    startedRevision = revision
                    let effective = try #require(savedDefinition)
                    response.run = .init(.init(id: id, definition: effective, instances: [], createdAt: Date(), authorizationExpiresAt: expires), currentInstances: [])
                default: break
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            navigation.open(for: original.workspacePane, route: "local")
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 1_100), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowAgentListView(
                    endpoint: endpoint,
                    pane: original.workspacePane,
                    navigation: navigation,
                    openAgent: { _ in },
                    createAgent: nil
                )
            }.environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [original, competing])).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            _ = try press(await waitForElement("workflow-agent-create", in: window))
            _ = try press(await waitForElement("workflow-add-agent-step", in: window))
            _ = try press(await waitUntilElementWithPrefix("workflow-choose-role-", in: window))
            let saveAndRun = try await waitForElement("workflow-save-and-run", in: window)
            #expect(!isEnabled(saveAndRun), "New blank workflow must require a name before saving")
            try await setTextField("workflow-name-field", to: "Code review check", in: window)
            try await waitUntil("Save and run enabled") { isEnabled(saveAndRun) }
            _ = press(saveAndRun)

            let startConfirm = try await waitForElement("workflow-start-confirm", in: window)
            if mode == "matching" {
                try await waitUntil("Start enabled for matching revision") { isEnabled(startConfirm) }
                _ = press(startConfirm)
                try await waitUntil("Start submitted") { startCount == 1 }
                #expect(startedRevision == 1)
            } else {
                try await waitUntil("Revision change error displayed") {
                    containsText("The configuration changed", in: window)
                }
                #expect(!isEnabled(startConfirm))
                _ = press(startConfirm)
                try await Task.sleep(for: .milliseconds(100))
                #expect(startCount == 0)
            }
        }

        @Test(arguments: ["history-rerun", "run-detail-rerun", "normal-start"])
        func rerunAttachmentMetadataExcludesReplacedDefaultAttachments(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            func makeAttachment(_ label: String) -> AgentWorkflowAttachment {
                AgentWorkflowAttachment(name: "\(label).png", mediaType: "image/png", byteCount: 64, sha256: String(repeating: "a", count: 64))
            }
            let stepAttachment = makeAttachment("step")
            let defaultAttachments = (0..<16).map { makeAttachment("default-\($0)") }
            let rerunAttachments = (0..<17).map { makeAttachment("rerun-\($0)") }
            let allAttachments = Dictionary(uniqueKeysWithValues: ([stepAttachment] + defaultAttachments + rerunAttachments).map { ($0.id, $0) })

            let node = AgentWorkflowNode(name: "Review", content: .init(text: "Step", attachmentIDs: [stepAttachment.id]))
            let savedDefinition = AgentWorkflowDefinition(
                name: "Many Images",
                hostID: hostID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id,
                initialInput: .init(text: "DEFAULT", attachmentIDs: defaultAttachments.map(\.id))
            )
            var frozenDefinition = savedDefinition
            frozenDefinition.initialInput = .init(text: "RERUN", attachmentIDs: rerunAttachments.map(\.id))
            var completed = AgentWorkflowRun(definition: frozenDefinition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            completed.status = .completed

            var requestedAttachmentBatches: [Set<UUID>] = []
            var startedInput: AgentWorkflowInput?
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [.init(savedDefinition)], nextOffset: nil)
                case .runs: response.runs = .init(items: [.init(completed)], nextOffset: nil)
                case .definition: response.definition = savedDefinition
                case .run: response.run = .init(completed, currentInstances: [])
                case .runDefinition: response.definition = frozenDefinition
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case let .attachments(ids):
                    requestedAttachmentBatches.append(Set(ids))
                    guard ids.count <= AgentWorkflowWire.maximumAttachments else {
                        throw AgentWorkflowError("Read up to 32 attachments at a time.")
                    }
                    response.attachments = ids.compactMap { allAttachments[$0] }
                case let .start(_, _, id, expires, input, _, _, _, _, _, _, _, _):
                    startedInput = input
                    response.run = .init(.init(id: id, definition: savedDefinition, instances: [], createdAt: Date(), authorizationExpiresAt: expires), currentInstances: [])
                default: break
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            let root: AnyView
            if mode == "run-detail-rerun" {
                navigation.path = [.host("local"), .run(route: "local", hostID: hostID, id: completed.id)]
                root = AnyView(NavigationStack {
                    AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: completed.id, openAgent: { _ in }, navigation: navigation)
                })
            } else {
                navigation.path = [.host("local")]
                root = AnyView(AgentWorkflowsView(endpoints: { [endpoint] }, openAgent: { _, _ in }, navigation: navigation, usesSplitView: true))
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 920, height: 760), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: root.environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID)).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            if mode == "history-rerun" {
                try await waitUntil("History rerun visible") { element("workflow-rerun-\(completed.id)", in: window) != nil }
                _ = try press(#require(element("workflow-rerun-\(completed.id)", in: window)))
            } else if mode == "run-detail-rerun" {
                try await waitUntil("Run again button visible") { element("workflow-run-again", in: window) != nil }
                _ = try press(#require(element("workflow-run-again", in: window)))
            } else {
                try await waitUntil("Quick start visible") { element("workflow-quick-start-\(savedDefinition.id)", in: window) != nil }
                _ = try press(#require(element("workflow-quick-start-\(savedDefinition.id)", in: window)))
            }

            let confirm = try await waitForElement("workflow-start-confirm")
            try await waitUntil("Start enabled without hitting 32-attachment limit") { isEnabled(confirm) }
            let expectedRequested: Set<UUID> = mode == "normal-start"
                ? Set([stepAttachment.id] + defaultAttachments.map(\.id))
                : Set([stepAttachment.id] + rerunAttachments.map(\.id))
            #expect(requestedAttachmentBatches.contains(expectedRequested))
            if mode != "normal-start" {
                let defaultSet = Set(defaultAttachments.map(\.id))
                #expect(requestedAttachmentBatches.allSatisfy { $0.isDisjoint(with: defaultSet) })
            }

            _ = press(confirm)
            try await waitUntil("Start submitted") { startedInput != nil }
            #expect(startedInput?.attachmentIDs == (mode == "normal-start" ? defaultAttachments.map(\.id) : rerunAttachments.map(\.id)))
        }

        @Test
        func startConflictRunDetailHidesRerunAndPreservesStartDraft() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let node = AgentWorkflowNode(name: "Brief", content: .init(text: "Step"))
            let saved = AgentWorkflowDefinition(name: "Workflow A", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Keep my draft"))
            var conflictDefinition = saved
            conflictDefinition.name = "Workflow B"
            var conflictRun = AgentWorkflowRun(definition: conflictDefinition, instances: [], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600))
            conflictRun.status = .completed

            let rejection = AgentWorkflowStartRejection(
                "These Agents already belong to an unfinished workflow.",
                conflicts: [.init(run: .init(conflictRun), agentNames: ["Developer"])]
            )
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = saved
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .run: response.run = .init(conflictRun, currentInstances: [])
                case .runDefinition: response.definition = conflictDefinition
                case .invocations: response.invocations = .init(items: [], nextOffset: nil)
                case .start: response.startRejection = rejection
                default: break
                }
                return response
            }
            let hosting = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: saved.id,
                navigation: .init(),
                openAgent: { _ in }
            ).environment(AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID)).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 820), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            func textView(in view: NSView) -> AgentWorkflowTextInput.TextView? {
                (view as? AgentWorkflowTextInput.TextView) ?? view.subviews.lazy.compactMap { textView(in: $0) }.first
            }

            try await waitUntil("Start draft loaded") { textView(in: hosting)?.string == "Keep my draft" }
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Conflict link visible") { element("workflow-start-conflict-\(conflictRun.id)", in: window) != nil }
            _ = try press(#require(element("workflow-start-conflict-\(conflictRun.id)", in: window)))
            try await waitUntil("Conflict run detail loaded as Completed") {
                containsText("Completed", in: window) && element("workflow-run-refresh", in: window) != nil
            }
            #expect(element("workflow-run-again", in: window) == nil, "Conflict inspection detail without navigation must not offer Run again")

            _ = try press(#require(element("Back", in: window, attributeName: "accessibilityLabel")))
            try await waitUntil("Original Start draft preserved on return") { textView(in: hosting)?.string == "Keep my draft" }
        }

        @Test
        func emptyStateNewWorkflowOpensWithEmptyRequiredName() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            var saved: AgentWorkflowDefinition?
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions: response.definitions = .init(items: [], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .catalog: response.instances = .init(items: [], nextOffset: nil)
                case .attachments: response.attachments = []
                case let .save(definition, _, _):
                    try AgentWorkflowWire.validate(definition)
                    saved = definition
                    response.definition = definition
                default: break
                }
                return response
            }
            let navigation = AgentWorkflowNavigation()
            navigation.path = [.host("local")]
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 880, height: 820), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowsView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: navigation,
                usesSplitView: true
            ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            let newWorkflow = try await waitForElement("workflow-empty-blank", in: window)
            _ = press(newWorkflow)

            _ = try await waitForElement("workflow-name-required-hint", in: window)
            let nameField = try #require(textField("workflow-name-field", in: window))
            #expect(nameField.stringValue.isEmpty)
            let saveButton = try await waitForElement("workflow-editor-save", in: window)
            #expect(!isEnabled(saveButton))

            _ = try press(await waitForElement("workflow-add-content-step", in: window))
            try await setTextField("workflow-name-field", to: "Feature delivery", in: window)
            try await waitUntil("Save enabled after entering workflow name and step") { isEnabled(saveButton) }
            _ = press(saveButton)
            try await waitUntil("Workflow saved") { saved != nil }
            #expect(saved?.name == "Feature delivery")
        }

        @Test
        func builtInStartViewMaxRoundsLivePreviewInvalidInputReleaseToggleOldHostAndUnconfirmedRestore() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let devAgent = makeInstance(hostID: hostID, pid: 101, name: "Dev Agent", pluginID: "codex", readiness: .ready)
            let revAgent = makeInstance(hostID: hostID, pid: 102, name: "Rev Agent", pluginID: "claude-code", readiness: .ready)
            // Put both agents in the exact same directory so directory guard passes.
            let sharedDev = AgentWorkflowInstance(
                id: devAgent.id, hostID: hostID, pluginID: "codex", processID: 101, processRuntimeID: "rt-101",
                workspacePane: devAgent.workspacePane, paneID: "%101", conversationID: "conv-101",
                displayName: "Dev Agent", workingDirectory: "/work/shared",
                capabilities: devAgent.capabilities, readiness: .ready
            )
            let sharedRev = AgentWorkflowInstance(
                id: revAgent.id, hostID: hostID, pluginID: "claude-code", processID: 102, processRuntimeID: "rt-102",
                workspacePane: revAgent.workspacePane, paneID: "%102", conversationID: "conv-102",
                displayName: "Rev Agent", workingDirectory: "/work/shared",
                capabilities: revAgent.capabilities, readiness: .ready
            )
            let roomStore = AgentWorkflowUITestHelpers.makeRoomStore(hostID: hostID, instances: [sharedDev, sharedRev])
            let roomID = try #require(roomStore.rooms.first?.id)
            let feature = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID)
            let release = try AgentWorkflowScenario.release.builtInDefinition(hostID: hostID)
            let investigation = try AgentWorkflowScenario.investigation.builtInDefinition(hostID: hostID)

            var startedOps: [(requestID: UUID, presetOptions: AgentWorkflowPresetOptions?)] = []
            var failFirstStartUncertain = false
            var rejectNextStart: AgentWorkflowStartRejection?
            var supportsPresetMaxRounds = true

            func makeEndpoint() -> AgentWorkflowEndpoint {
                AgentWorkflowEndpoint(
                    id: "local",
                    name: "This Mac",
                    connected: { true },
                    supported: { true },
                    supportsDirectoryGuard: { true },
                    supportsRoomWorkflows: { true },
                    supportsEnhancements: { true },
                    supportsPresetMaxRounds: { supportsPresetMaxRounds }
                ) { request in
                    var response = AgentWorkflowResponse(hostID: hostID)
                    switch request.operation {
                    case let .definition(id):
                        if id == feature.id {
                            response.definition = feature
                        } else if id == release.id {
                            response.definition = release
                        } else {
                            response.definition = investigation
                        }
                    case .catalog:
                        response.instances = .init(items: [sharedDev, sharedRev], nextOffset: nil)
                    case .roomCatalog:
                        response.roomCatalog = .init(roomID: roomID, instances: [sharedDev, sharedRev], hosts: [])
                    case .runs:
                        response.runs = .init(items: [], nextOffset: nil)
                    case .attachments:
                        response.attachments = []
                    case let .start(defID, _, reqID, expiresAt, _, _, _, _, _, _, _, presetOptions, _):
                        startedOps.append((reqID, presetOptions))
                        if failFirstStartUncertain {
                            failFirstStartUncertain = false
                            throw AgentWorkflowError("Timed out waiting for Host.")
                        }
                        if let rejection = rejectNextStart {
                            rejectNextStart = nil
                            response.startRejection = rejection
                            return response
                        }
                        let scenario = try #require(AgentWorkflowScenario.builtIn(id: defID))
                        let expanded = try scenario.builtInDefinition(hostID: hostID, options: presetOptions)
                        let run = AgentWorkflowRun(id: reqID, definition: expanded, instances: [sharedDev, sharedRev], createdAt: Date(), authorizationExpiresAt: expiresAt, roomID: roomID)
                        response.run = .init(run, currentInstances: [sharedDev, sharedRev])
                    default:
                        break
                    }
                    return response
                }
            }

            // 1. Embedded Feature StartView: live preview, Duplicate inherits rounds, dirty flag, invalid input disables Duplicate, Reset restores default.
            let nav = AgentWorkflowNavigation()
            nav.path = [.host("local"), .configuration(route: "local", hostID: hostID, id: feature.id)]
            nav.configurationPresentation = .quickStart
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 860), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: feature.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: nav,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            window.orderBack(nil)
            defer { window.close() }

            try await waitUntil("Feature embedded StartView renders Max rounds field with default 30") {
                textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "30"
                    && containsText("Up to 30 rounds", in: window)
                    && element("workflow-duplicate-configuration", in: window).map(isEnabled) == true
            }
            #expect(nav.activeStartDraft?.hasUncommittedChanges == false)

            // Valid custom input updates live preview & marks draft dirty (purely from Max rounds).
            try await setTextField("workflow-start-preset-max-rounds-field", to: "5", in: window)
            try await waitUntil("Live preview updates to Up to 5 rounds and marks draft dirty") {
                containsText("Up to 5 rounds", in: window)
                    && nav.activeStartDraft?.hasUncommittedChanges == true
                    && element("workflow-duplicate-configuration", in: window).map(isEnabled) == true
            }

            // Duplicate inherits custom max rounds (5) into editor sheet (D4).
            _ = try press(#require(element("workflow-duplicate-configuration", in: window)))
            try await waitUntil("Duplicate editor inherits 5 rounds") {
                window.sheets.contains { containsText("up to 5 rounds", in: $0) }
            }
            if let sheet = window.sheets.first {
                window.endSheet(sheet)
            }
            try await waitUntil("Duplicate sheet closed") { window.sheets.isEmpty }

            // Invalid inputs preserve raw text, show inline error, mark dirty, and disable Duplicate (P2 #4).
            for invalid in ["", "0", "-1", "abc", "2147483648"] {
                try await setTextField("workflow-start-preset-max-rounds-field", to: invalid, in: window)
                try await waitUntil("Embedded invalid input '\(invalid)' blocks Duplicate and marks dirty") {
                    textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == invalid
                        && element("workflow-start-preset-max-rounds-error", in: window) != nil
                        && element("workflow-duplicate-configuration", in: window).map { !isEnabled($0) } == true
                        && nav.activeStartDraft?.hasUncommittedChanges == true
                }
            }

            // Reset button restores default 30, clears error & dirty flag, and re-enables Duplicate.
            _ = try press(#require(element("workflow-start-preset-max-rounds-reset", in: window)))
            try await waitUntil("Reset restores default 30 and clears dirty flag") {
                textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "30"
                    && element("workflow-start-preset-max-rounds-error", in: window) == nil
                    && containsText("Up to 30 rounds", in: window)
                    && element("workflow-duplicate-configuration", in: window).map(isEnabled) == true
                    && nav.activeStartDraft?.hasUncommittedChanges == false
            }

            // 2. Sheet Feature StartView (auto-prebinds both roles): invalid input disables Start, unconfirmed pending start preserves requestID & rounds across reopen, confirmed start resets next open to default 30.
            let sheetNav = AgentWorkflowNavigation()
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: feature.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .sheet,
                navigation: sheetNav,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            try await waitUntil("Sheet StartView auto-binds both roles and enables Start") {
                textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "30"
                    && containsText("Up to 30 rounds", in: window)
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
            }

            for invalid in ["", "0", "-1", "abc", "2147483648"] {
                try await setTextField("workflow-start-preset-max-rounds-field", to: invalid, in: window)
                try await waitUntil("Sheet invalid input '\(invalid)' disables Start") {
                    textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == invalid
                        && element("workflow-start-preset-max-rounds-error", in: window) != nil
                        && element("workflow-start-confirm", in: window).map { !isEnabled($0) } == true
                }
            }
            _ = try press(#require(element("workflow-start-preset-max-rounds-reset", in: window)))
            try await waitUntil("Sheet Reset re-enables Start") {
                textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "30"
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
            }

            try await setTextField("workflow-start-preset-max-rounds-field", to: "7", in: window)
            try await waitUntil("Custom 7 applied in sheet summary") { containsText("Up to 7 rounds", in: window) }
            failFirstStartUncertain = true
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Unconfirmed start banner appears") {
                element("workflow-start-unconfirmed", in: window) != nil
                    && startedOps.count == 1
                    && startedOps[0].presetOptions == AgentWorkflowPresetOptions(maximumRounds: 7)
            }
            let firstRequestID = startedOps[0].requestID

            // Remount sheet StartView: unconfirmed draft restores "7" and Retry sends identical requestID & maximumRounds: 7.
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: feature.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .sheet,
                navigation: sheetNav,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            try await waitUntil("Reopened StartView restores unconfirmed 7 rounds") {
                textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "7"
                    && element("workflow-start-unconfirmed", in: window) != nil
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Retry succeeds with identical requestID and rounds") {
                startedOps.count == 2
                    && startedOps[1].requestID == firstRequestID
                    && startedOps[1].presetOptions == AgentWorkflowPresetOptions(maximumRounds: 7)
            }

            // Reopening Feature after confirmed start restores default 30 (D1 / P2 #4).
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: feature.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .sheet,
                navigation: sheetNav,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            try await waitUntil("Fresh open after confirmed start restores default 30") {
                textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "30"
                    && element("workflow-start-unconfirmed", in: window) == nil
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
            }

            // 2. Non-looping Investigation hides Max rounds completely (D2).
            let invNav = AgentWorkflowNavigation()
            invNav.path = [.host("local"), .configuration(route: "local", hostID: hostID, id: investigation.id)]
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: investigation.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: invNav,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            try await waitUntil("Investigation loads without Max rounds") {
                containsText("Investigation", in: window)
                    && element("workflow-start-confirm", in: window) != nil
            }
            #expect(element("workflow-start-preset-max-rounds-field", in: window) == nil)

            // 3. Release Publish toggle: off hides Max rounds; on shows default 10; off clears custom 4; on restores 10 (D2 / P2 #4).
            let relNav = AgentWorkflowNavigation()
            relNav.path = [.host("local"), .configuration(route: "local", hostID: hostID, id: release.id)]
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: release.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: relNav,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            try await waitUntil("Release loads with Publish off and no Max rounds") {
                element("workflow-start-preset-publish", in: window) != nil
                    && element("workflow-start-preset-max-rounds-field", in: window) == nil
            }
            _ = try press(#require(element("workflow-start-preset-publish", in: window)))
            try await waitUntil("Publish ON reveals Max rounds default 10") {
                textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "10"
                    && containsText("Up to 10 rounds", in: window)
            }
            try await setTextField("workflow-start-preset-max-rounds-field", to: "4", in: window)
            try await waitUntil("Release custom 4 applied") { containsText("Up to 4 rounds", in: window) }

            // #4a: Remounting Release StartView with persisted Publish + custom 4 rounds MUST NOT silently reset to 10.
            try await waitUntil("Release custom 4 persisted in draft") {
                relNav.localStartDraft(for: .init(route: "local", hostID: hostID, definitionID: release.id))?.presetOptions
                    == AgentWorkflowPresetOptions(publish: true, maximumRounds: 4)
            }
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: release.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: relNav,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            try await waitUntil("Restored Release draft shows custom 4 rounds") {
                textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "4"
                    && containsText("Up to 4 rounds", in: window)
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "4")
            #expect(containsText("Up to 4 rounds", in: window))

            // #4a sibling: Invalid raw text ("0") on Release + Publish also survives remount without resetting to 10.
            try await setTextField("workflow-start-preset-max-rounds-field", to: "0", in: window)
            try await waitUntil("Release invalid '0' persisted") {
                relNav.localStartDraft(for: .init(route: "local", hostID: hostID, definitionID: release.id))?.presetMaxRoundsText == "0"
                    && element("workflow-start-preset-max-rounds-error", in: window) != nil
                    && element("workflow-duplicate-configuration", in: window).map { !isEnabled($0) } == true
            }
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: release.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: relNav,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            try await waitUntil("Restored Release draft keeps invalid raw '0'") {
                textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "0"
                    && element("workflow-start-preset-max-rounds-error", in: window) != nil
                    && element("workflow-duplicate-configuration", in: window).map { !isEnabled($0) } == true
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "0")

            // Preserved path: Interactive Publish OFF hides & clears, then Publish ON restores default 10.
            _ = try press(#require(element("workflow-start-preset-publish", in: window)))
            try await waitUntil("Publish OFF hides Max rounds and clears override") {
                element("workflow-start-preset-max-rounds-field", in: window) == nil
                    && !containsText("Up to 4 rounds", in: window)
            }
            _ = try press(#require(element("workflow-start-preset-publish", in: window)))
            try await waitUntil("Publish ON again restores default 10") {
                textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "10"
                    && containsText("Up to 10 rounds", in: window)
            }

            // #4b + #4a sibling (cross-window):
            // 1. Sibling window B starts Feature with 7 rounds -> timeout stores shared unconfirmed request.
            // 2. Embedded window A loads that shared unconfirmed 7-round request.
            // 3. Window B retries and confirms -> Window A automatically resets from 7 back to default 30 (and does NOT re-persist 7 as a draft).
            let sharedStore = AgentWorkflowUnconfirmedStartStore()
            let navA = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            let navB = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            navA.path = [.host("local"), .configuration(route: "local", hostID: hostID, id: feature.id)]
            navA.configurationPresentation = .quickStart
            let featureKey = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: feature.id)

            let winB = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 860), styleMask: .titled, backing: .buffered, defer: false)
            winB.isReleasedWhenClosed = false
            winB.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: feature.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .sheet,
                navigation: navB,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winB.orderBack(nil)
            defer { winB.close() }

            try await waitUntil("Window B ready") {
                textField("workflow-start-preset-max-rounds-field", in: winB)?.stringValue == "30"
                    && element("workflow-start-confirm", in: winB).map(isEnabled) == true
            }
            try await setTextField("workflow-start-preset-max-rounds-field", to: "7", in: winB)
            failFirstStartUncertain = true
            let opsBeforeDual = startedOps.count
            _ = try press(#require(element("workflow-start-confirm", in: winB)))
            try await waitUntil("Window B timed out and recorded shared 7-round unconfirmed start") {
                startedOps.count == opsBeforeDual + 1
                    && element("workflow-start-unconfirmed", in: winB) != nil
                    && sharedStore.draft(for: featureKey)?.presetOptions == AgentWorkflowPresetOptions(maximumRounds: 7)
            }

            // Mount embedded Window A on the same configuration: it restores the unconfirmed 7-round start.
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: feature.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: navA,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            try await waitUntil("Window A displays shared unconfirmed 7-round start") {
                textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "7"
                    && containsText("Up to 7 rounds", in: window)
                    && element("workflow-start-unconfirmed", in: window) != nil
            }

            // Window B retries and succeeds -> Window A resets to default 30 rounds without re-persisting 7.
            _ = try press(#require(element("workflow-start-confirm", in: winB)))
            try await waitUntil("Window B confirmed and Window A reset back to default 30 rounds") {
                startedOps.count == opsBeforeDual + 2
                    && textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "30"
                    && containsText("Up to 30 rounds", in: window)
                    && element("workflow-start-unconfirmed", in: window) == nil
                    && navA.localStartDraft(for: featureKey)?.presetOptions == nil
            }

            // #4b round 2 (cross-window definite rejection):
            // Window A sets Feature to 7 rounds + Commit ON and times out -> Window B takes over retry
            // and receives a definite Host start rejection -> Window A exits Retry mode while PRESERVING
            // both 7 rounds and Commit ON (and can then submit a fresh confirmed start with those options).
            try await setTextField("workflow-start-preset-max-rounds-field", to: "7", in: window)
            _ = try press(#require(element("workflow-start-preset-commit", in: window)))
            try await waitUntil("Window A configured Feature with 7 rounds and Commit ON") {
                textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "7"
                    && containsText("Up to 7 rounds", in: window)
                    && navA.localStartDraft(for: featureKey)?.presetOptions == AgentWorkflowPresetOptions(commit: true, maximumRounds: 7)
            }
            failFirstStartUncertain = true
            let opsBeforeRejectedDual = startedOps.count
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Window A timed out and stored shared unconfirmed 7-round + Commit start") {
                startedOps.count == opsBeforeRejectedDual + 1
                    && element("workflow-start-unconfirmed", in: window) != nil
                    && sharedStore.draft(for: featureKey)?.presetOptions == AgentWorkflowPresetOptions(commit: true, maximumRounds: 7)
            }

            let navBReject = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            let winBReject = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 860), styleMask: .titled, backing: .buffered, defer: false)
            winBReject.isReleasedWhenClosed = false
            winBReject.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: feature.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .sheet,
                navigation: navBReject,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winBReject.orderBack(nil)
            defer { winBReject.close() }

            try await waitUntil("Window B loaded shared unconfirmed 7-round + Commit start") {
                element("workflow-start-unconfirmed", in: winBReject) != nil
                    && textField("workflow-start-preset-max-rounds-field", in: winBReject)?.stringValue == "7"
                    && element("workflow-start-confirm", in: winBReject).map(isEnabled) == true
            }
            rejectNextStart = AgentWorkflowStartRejection("Dev Agent is currently busy in another workflow.")
            _ = try press(#require(element("workflow-start-confirm", in: winBReject)))
            try await waitUntil("Window B retry rejected -> Window A exits Retry while preserving 7 rounds and Commit ON") {
                startedOps.count == opsBeforeRejectedDual + 2
                    && element("workflow-start-unconfirmed", in: window) == nil
                    && textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "7"
                    && containsText("Up to 7 rounds", in: window)
                    && navA.localStartDraft(for: featureKey)?.pendingStart == nil
                    && navA.localStartDraft(for: featureKey)?.presetOptions == AgentWorkflowPresetOptions(commit: true, maximumRounds: 7)
            }
            // Submitting a fresh start from Window A sends the preserved 7 rounds + Commit ON, then resets to default 30.
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Window A fresh start after rejection uses preserved 7 rounds + Commit and resets after confirm") {
                startedOps.count == opsBeforeRejectedDual + 3
                    && startedOps.last?.presetOptions == AgentWorkflowPresetOptions(commit: true, maximumRounds: 7)
                    && textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "30"
                    && containsText("Up to 30 rounds", in: window)
                    && navA.localStartDraft(for: featureKey)?.presetOptions == nil
            }

            // #4b round 2 sibling (Release Publish + custom rounds preserved on cross-window rejection):
            let relKey = AgentWorkflowNavigation.StartDraftKey(route: "local", hostID: hostID, definitionID: release.id)
            let navRelB = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            let winRelB = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 860), styleMask: .titled, backing: .buffered, defer: false)
            winRelB.isReleasedWhenClosed = false
            winRelB.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: release.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .sheet,
                navigation: navRelB,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            winRelB.orderBack(nil)
            defer { winRelB.close() }
            try await waitUntil("Release Window B ready") {
                element("workflow-start-preset-publish", in: winRelB) != nil
                    && element("workflow-start-confirm", in: winRelB).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-preset-publish", in: winRelB)))
            try await waitUntil("Release Publish ON reveals Max rounds") {
                textField("workflow-start-preset-max-rounds-field", in: winRelB)?.stringValue == "10"
            }
            try await setTextField("workflow-start-preset-max-rounds-field", to: "4", in: winRelB)
            try await waitUntil("Release Window B set to Publish ON + 4 rounds") {
                containsText("Up to 4 rounds", in: winRelB)
            }
            failFirstStartUncertain = true
            let opsBeforeRelReject = startedOps.count
            _ = try press(#require(element("workflow-start-confirm", in: winRelB)))
            try await waitUntil("Release Window B timed out with Publish ON + 4 rounds") {
                startedOps.count == opsBeforeRelReject + 1
                    && element("workflow-start-unconfirmed", in: winRelB) != nil
                    && sharedStore.draft(for: relKey)?.presetOptions == AgentWorkflowPresetOptions(publish: true, maximumRounds: 4)
            }
            let navRelA = AgentWorkflowNavigation(unconfirmedStartStore: sharedStore)
            navRelA.path = [.host("local"), .configuration(route: "local", hostID: hostID, id: release.id)]
            navRelA.configurationPresentation = .quickStart
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: release.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .embedded(onOpenDetails: { }, onEdit: { }, onDeleted: nil),
                navigation: navRelA,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            try await waitUntil("Release Window A loaded shared unconfirmed Publish ON + 4 rounds start") {
                element("workflow-start-unconfirmed", in: window) != nil
                    && textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "4"
                    && containsText("Up to 4 rounds", in: window)
            }
            rejectNextStart = AgentWorkflowStartRejection("Dev Agent is currently busy in another workflow.")
            _ = try press(#require(element("workflow-start-confirm", in: winRelB)))
            try await waitUntil("Release Window B retry rejected -> Window A preserves Publish ON and 4 rounds") {
                startedOps.count == opsBeforeRelReject + 2
                    && element("workflow-start-unconfirmed", in: window) == nil
                    && textField("workflow-start-preset-max-rounds-field", in: window)?.stringValue == "4"
                    && containsText("Up to 4 rounds", in: window)
                    && navRelA.localStartDraft(for: relKey)?.pendingStart == nil
                    && navRelA.localStartDraft(for: relKey)?.presetOptions == AgentWorkflowPresetOptions(publish: true, maximumRounds: 4)
            }

            // 4. Older Host (supportsEnhancements: true, supportsPresetMaxRounds: false) disables Max rounds while keeping Commit & Start working.
            supportsPresetMaxRounds = false
            let oldHostNav = AgentWorkflowNavigation()
            window.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: makeEndpoint(),
                hostID: hostID,
                definitionID: feature.id,
                initialActiveRuns: [],
                preboundAgent: sharedDev.target,
                presentationStyle: .sheet,
                navigation: oldHostNav,
                openAgent: { _ in }
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            try await waitUntil("Older Host disables Max rounds with upgrade hint while Commit and Start stay enabled") {
                element("workflow-start-preset-max-rounds-unsupported", in: window) != nil
                    && textField("workflow-start-preset-max-rounds-field", in: window)?.isEnabled == false
                    && element("workflow-start-preset-commit", in: window).map(isEnabled) == true
                    && element("workflow-start-confirm", in: window).map(isEnabled) == true
            }
            _ = try press(#require(element("workflow-start-preset-commit", in: window)))
            try await Task.sleep(for: .milliseconds(50))
            let opsBeforeOldHost = startedOps.count
            _ = try press(#require(element("workflow-start-confirm", in: window)))
            try await waitUntil("Older Host starts cleanly with Commit and nil maximumRounds") {
                startedOps.count == opsBeforeOldHost + 1
                    && startedOps.last?.presetOptions == AgentWorkflowPresetOptions(commit: true, maximumRounds: nil)
            }
        }
    }
#endif

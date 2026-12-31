import CtrlxLoopbackTestSupport
import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import AppKit
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import SwiftUI
import Testing
import WebKit
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct OrbiePanelTests {
    @Test(arguments: [false, true], [".", "docs", "notes.txt", "guide.md", "image.png"])
    func remoteReplyFileLinksOpenDirectoriesAndPreservePreviews(orbiter: Bool, path: String) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            let manager = try await ViewerConnectionManager()
            let host = PairedHost(id: "source-host", hostName: "Remote Host", username: "test", partnerPublicKey: "", partnerPublicKeyId: "test")
            let hostID = UUID(), messageID = UUID()
            let instance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 42,
                processRuntimeID: "42:start",
                workspacePane: .init(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%7",
                conversationID: "native",
                displayName: "Source Agent",
                workingDirectory: "/Host/worktree",
                capabilities: .init(maximumInputBytes: 32_000),
                readiness: .ready
            )
            let conversation = orbiter ? "\(hostID.uuidString)/\(instance.agentID.paneID.uuidString)" : OrbieChatWire.mainConversation
            let context = RepositoryFileContext(pluginID: "codex", sessionID: "native", projectDirectory: "/Host/worktree")
            let isDirectory = path == "." || path == "docs"
            let resolved = path == "." ? context.projectDirectory : context.projectDirectory + "/" + path
            let directory = isDirectory ? resolved : context.projectDirectory
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.setColor(NSColor(deviceRed: 0, green: 0, blue: 1, alpha: 1), atX: 0, y: 0)
            let data = path == "image.png" ? try #require(bitmap.representation(using: .png, properties: [:])) : Data("# Host document\nContents".utf8)
            let kind: FileBrowserKind = isDirectory ? .directory : path == "image.png" ? .image : path == "guide.md" ? .markdown : .text
            let entry = FileBrowserEntry(path: resolved, name: (resolved as NSString).lastPathComponent, kind: kind, size: data.count, revision: "one")
            var listed: [String] = [], read: [String] = [], previews: [String] = []
            let source = FileBrowserSource(id: host.id, paneID: instance.paneID) { operation in
                switch operation {
                case let .repositoryInfo(requested, received):
                    #expect(requested == path && received == context)
                    return .info(entry)
                case let .list(requested, _, _):
                    let current = try #require(requested)
                    listed.append(current)
                    return .listing(.init(directory: current, homeDirectory: "/Host", entries: isDirectory ? [] : [entry], nextOffset: nil, revision: "one"))
                case let .info(requested):
                    #expect(requested == resolved)
                    return .info(entry)
                case let .read(requested, offset, revision):
                    #expect(requested == resolved && revision == "one")
                    read.append(requested)
                    return .chunk(.init(path: requested, revision: revision, offset: offset, data: data.subdata(in: offset..<data.count)))
                default: throw FileBrowserError.message("Unexpected file operation")
                }
            }
            var snapshot = OrbieChatSnapshot(hostID: hostID)
            snapshot.conversationID = conversation
            snapshot.messages = [.init(id: messageID, text: "Open source", answer: "[Open target](repo:\(path))")]
            snapshot.conversations = [.init(id: conversation, title: "Source chat")]
            let endpoint = OrbieChatEndpoint(id: host.id, name: host.displayName, connected: { true }, supported: { true }) { request in
                #expect(request.expectedHostID == hostID && !request.operation.isMutation)
                var response = OrbieChatResponse(hostID: hostID)
                switch request.operation {
                case let .snapshot(selected, _):
                    #expect(selected == conversation)
                    response.snapshot = snapshot
                case let .fileSource(selected, id):
                    #expect(selected == conversation && id == messageID)
                    response.fileSource = .init(messageID: id, context: context, instance: instance)
                default: throw AgentWorkflowError("Unexpected chat operation")
                }
                return response
            }
            let coordinator = AppCoordinator()
            let content = RemoteOrbieConversation(host: host, target: .init(pairID: host.id, conversationID: conversation, hostID: hostID), manager: manager, endpoint: endpoint, fileAccess: { file in
                #expect(file.messageID == messageID && file.context == context && file.instance.hostID == hostID)
                return .init(source: source, preview: { relative, absolute in
                    previews.append(relative)
                    return .init(link: .init(path: relative, paneID: instance.paneID, hostID: host.id), context: context, source: source, path: absolute)
                })
            }).environment(coordinator).environment(\.scenePhase, .active)
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 800, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: content)
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close()
                window.contentView = nil
            }
            func renderer(in view: NSView) -> WKWebView? {
                if let web = view as? WKWebView {
                    return web
                }
                return view.subviews.lazy.compactMap { renderer(in: $0) }.first
            }
            var web: WKWebView?
            for _ in 0..<100 {
                if let candidate = renderer(in: hosting), (try? await candidate.evaluateJavaScript("!!document.querySelector('a.repo')")) as? Bool == true {
                    web = candidate
                    break
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            let chat = try #require(web)
            #expect(window.sheets.isEmpty && listed.isEmpty)
            _ = try await chat.evaluateJavaScript("document.querySelector('a.repo').click()")
            let prefersPreview = path == "guide.md" || path == "image.png"
            for _ in 0..<100 {
                if !window.sheets.isEmpty && (prefersPreview ? read.contains(resolved) : listed.contains(directory) && (isDirectory || read.contains(resolved))) {
                    break
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            #expect(window.sheets.count == 1)
            if prefersPreview {
                #expect(listed.isEmpty && read.contains(resolved) && previews.contains(path))
            } else {
                #expect(listed.contains(directory) && previews.isEmpty)
                #expect(isDirectory ? read.isEmpty : read.contains(resolved))
            }
        }
    }

    @Test
    func localOrbieNotificationOpensChatAfterItsTerminalCloses() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-orbie-notification-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID(), paneID = UUID()
            let store = OrbieStore(paths: .init(stateRootOverride: root), hostID: hostID)
            var record = OrbieRecord(hostID: hostID)
            record.creation = .init(
                id: UUID(),
                pluginID: "codex",
                providerID: nil,
                directory: root.path,
                pane: .init(serverID: "closed", sessionID: UUID(), windowID: UUID(), paneID: paneID)
            )
            try await store.save(record)
            let workflows = AgentWorkflowService(store: .init(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID), scan: { _ in [] }, schedule: { _ in Issue.record("Notification taps must not submit work") })
            let orbie = try OrbieService(store: store, interaction: await AgentInteractionTestSupport.readOnly(root: root, hostID: hostID, workflows: workflows), launch: { _ in throw CancellationError() }, locateCreation: { _ in nil })
            await orbie.refresh(inspect: false)
            orbie.draft = "Keep local draft"
            let coordinator = AppCoordinator()
            coordinator.orbie = orbie
            coordinator.agentRuntimeCatalog = .init(hostID: hostID) { _ in [] }
            var opened = 0
            coordinator.orbiePanel.start { opened += 1 }
            coordinator.orbiePanel.selectedChatID = "another conversation"
            coordinator.openAgentNotification(.init(hostID: hostID, paneID: paneID), pairID: nil)
            #expect(opened == 1 && coordinator.orbiePanel.selectedChatID == nil)
            #expect(coordinator.pendingMenuBarSelection == nil && coordinator.notificationNavigationIssue == nil)
            #expect(orbie.draft == "Keep local draft")
            #expect(try await workflows.snapshot().runs.isEmpty)
            coordinator.orbiePanel.stop()
        }
    }

    @Test(arguments: [false, true])
    func remoteNotificationChatLoadsTheSelectedConversationWithoutSending(orbiter: Bool) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            let manager = try await ViewerConnectionManager()
            let host = PairedHost(id: "remote-pair", hostName: "Remote Host", username: "test", partnerPublicKey: "", partnerPublicKeyId: "test")
            let hostID = UUID(), paneID = UUID()
            let conversation = orbiter ? "\(hostID.uuidString)/\(paneID.uuidString)" : OrbieChatWire.mainConversation
            let drafts = OrbieChatDrafts()
            drafts.setText("Keep this remote draft", host: host.id, conversation: conversation)
            var snapshot = OrbieChatSnapshot(hostID: hostID)
            snapshot.conversationID = conversation
            snapshot.title = orbiter ? "Remote Orbiter" : "Remote Orbie"
            snapshot.conversations = [.init(id: conversation, title: snapshot.title)]
            snapshot.messages = [.init(id: UUID(), text: "Question", answer: "Remote verified reply")]
            var requests: [ManageOrbieChat] = []
            let endpoint = OrbieChatEndpoint(id: host.id, name: host.displayName, connected: { true }, supported: { true }) { request in
                requests.append(request)
                #expect(!request.operation.isMutation)
                var response = OrbieChatResponse(hostID: hostID)
                response.snapshot = snapshot
                return response
            }
            let coordinator = AppCoordinator()
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 680, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: RemoteOrbieConversation(host: host, target: .init(pairID: host.id, conversationID: conversation, hostID: hostID), manager: manager, endpoint: endpoint).environment(coordinator).environment(\.scenePhase, .active))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            func renderer(in view: NSView) -> WKWebView? {
                if let web = view as? WKWebView {
                    return web
                }
                return view.subviews.lazy.compactMap { renderer(in: $0) }.first
            }
            var rendered = false
            for _ in 0..<100 {
                if let web = renderer(in: hosting), let text = try? await web.evaluateJavaScript("document.body.innerText") as? String, text.contains("Remote verified reply") {
                    rendered = true
                    break
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            #expect(rendered)
            #expect(!requests.isEmpty && requests.allSatisfy { $0.expectedHostID == hostID })
            #expect(requests.first?.operation == .snapshot(conversationID: conversation, endingAt: nil))
            #expect(drafts.draft(host: host.id, conversation: conversation).text == "Keep this remote draft")
            #expect(drafts.draft(host: host.id, conversation: conversation).attempt == nil)
        }
    }

    private actor ScanGate {
        var started = false
        private var released = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            guard !released else { return }
            started = true
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    @Test
    func openAgentTabRemainsEnabledDuringSlowInspection() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-orbie-refresh-ui-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let store = OrbieStore(paths: .init(stateRootOverride: root.appendingPathComponent("state")), hostID: hostID)
            var record = OrbieRecord(hostID: hostID)
            record.enabled = true
            record.creation = .init(id: UUID(), pluginID: "codex", providerID: nil, directory: root.path, pane: .init(serverID: "private", sessionID: UUID(), windowID: UUID(), paneID: UUID()))
            try await store.save(record)
            let gate = ScanGate()
            let workflows = AgentWorkflowService(store: .init(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID), scan: { _ in
                await gate.wait()
                return []
            }, schedule: { _ in Issue.record("Inspection must not submit work") })
            let orbie = try OrbieService(store: store, interaction: await AgentInteractionTestSupport.readOnly(root: root, hostID: hostID, workflows: workflows), launch: { _ in throw CancellationError() }, locateCreation: { _ in nil })
            await orbie.refresh(inspect: false)
            let refreshing = Task { await orbie.refresh() }
            defer { Task { await gate.release()
                await refreshing.value
            } }
            for _ in 0..<100 {
                if await gate.started {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await gate.started)
            let coordinator = AppCoordinator()
            coordinator.orbie = orbie
            coordinator.orbiePanel.markVisibleForTesting()
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 680), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator).environment(\.scenePhase, .active))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(200))
            hosting.layoutSubtreeIfNeeded()
            #expect(orbie.isRefreshing && !orbie.isBusy)
            let button = try #require(find("orbie-panel-terminal", in: hosting))
            #expect(find("Open Orbie Tab", in: hosting) != nil)
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            let implementation = try #require(button.method(for: selector))
            #expect(unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(button, selector))
            await gate.release()
            await refreshing.value
            #expect(try await workflows.snapshot().runs.isEmpty)
        }
    }

    @Test
    func creationFormChecksHostIdentityWithoutRequiringAnExistingTmuxServer() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-orbie-empty-host-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let ledger = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
            let workflows = AgentWorkflowService(store: ledger, scan: { _ in
                Issue.record("Preparing creation must not require an existing tmux server")
                throw AgentWorkflowError("No tmux server")
            }, schedule: { _ in })
            let coordinator = AppCoordinator()
            coordinator.agentWorkflowService = workflows
            coordinator.agentRuntimeCatalog = AgentRuntimeCatalog(hostID: hostID) { _ in throw AgentWorkflowError("No scan needed") }
            let creation = try await coordinator.workflowAgentCreation(hostID: hostID)
            #expect(creation.hostID == hostID)
            await #expect(throws: AgentWorkflowError.self) { try await coordinator.workflowAgentCreation(hostID: UUID()) }
            coordinator.agentWorkflowService = nil
            coordinator.agentRuntimeCatalog = nil
            await #expect(throws: AgentWorkflowError.self) { try await coordinator.workflowAgentCreation(hostID: hostID) }
        }
    }

    @Test(arguments: [520.0, 640.0])
    func emptyPanelKeepsCreationAndDraftVisible(width: Double) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-orbie-ui-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let store = OrbieStore(paths: CtrlxPaths(stateRootOverride: root.appendingPathComponent("state")), hostID: hostID)
            let ledger = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
            let workflows = AgentWorkflowService(store: ledger, scan: { _ in [] }, schedule: { _ in Issue.record("Opening the panel must not send") })
            let orbie = try OrbieService(store: store, interaction: await AgentInteractionTestSupport.readOnly(root: root, hostID: hostID, workflows: workflows), launch: { _ in throw CancellationError() }, locateCreation: { _ in nil })
            await orbie.refresh()
            orbie.draft = "Unsent panel draft"
            let coordinator = AppCoordinator()
            coordinator.orbie = orbie
            coordinator.orbiePanel.markVisibleForTesting()
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: width, height: 680), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator).environment(\.scenePhase, .active))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(200))
            hosting.layoutSubtreeIfNeeded()
            if let evidence = ProcessInfo.processInfo.environment["CTRLX_ORBIE_UI_EVIDENCE"], let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                let file = URL(fileURLWithPath: evidence).appendingPathComponent("orbie-panel-\(Int(width)).png")
                try bitmap.representation(using: .png, properties: [:])?.write(to: file)
            }
            for identifier in ["orbie-panel-setup", "orbie-panel-draft", "orbie-panel-send"] {
                let control = try #require(find(identifier, in: hosting))
                let frameSelector = NSSelectorFromString("accessibilityFrame")
                let implementation = try #require(control.method(for: frameSelector))
                let frame = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(control, frameSelector)
                #expect(frame.width > 0 && frame.height > 0)
                #expect(window.frame.contains(frame))
            }
            #expect(coordinator.localOrbieDrafts.draft(host: "local", conversation: "orbie").text == "Unsent panel draft")
            #expect(try await store.load().creation == nil)
        }
    }

    @Test(arguments: [MacOrbitersView.CreationSource.newConversation, .fork, .existingConversation])
    func orbiterFormShowsOneActionForItsSourceDuringInspection(source: MacOrbitersView.CreationSource) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            let f = try await AgentInteractionTestSupport()
            let pane = try f.create(UUID(), pluginID: "codex", title: "Existing conversation", directory: f.root.path)
            let service = await f.orbiters()
            let existing = try #require(service.instances.first { $0.workspacePane == pane })
            if source == .fork {
                _ = try await service.associate(existing)
            }
            service.draft = .init(title: "Review", goal: "Review this project", directory: f.root.path)
            let registry = PluginRegistry()
            await registry.enable("codex", host: MockPluginHost(), env: .init(
                pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                settings: Data(#"{"export_telemetry":false}"#.utf8), marketplaceSource: f.root
            ))
            let coordinator = AppCoordinator()
            coordinator.pluginRegistry = registry
            let gate = ScanGate()
            f.beforeScan = { await gate.wait() }
            let refreshing = Task { await service.refresh() }
            defer { Task { await gate.release()
                await refreshing.value
            } }
            for _ in 0..<100 {
                if await gate.started {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(await gate.started)
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 740, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: MacOrbitersView(
                service: service, initialSource: source, requestedForkSource: source == .fork ? existing : nil
            ).environment(coordinator).environment(\.scenePhase, .active))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(200))
            hosting.layoutSubtreeIfNeeded()
            let addingExisting = source == .existingConversation
            let actionID = addingExisting ? "orbiter-associate" : "orbiter-create"
            let draftFields = ["orbiter-title", "orbiter-goal", "orbiter-directory"]
            let sourceFields = addingExisting ? ["orbiter-conversation"] : draftFields
            for identifier in ["orbiter-source", "orbiter-search", actionID] + sourceFields {
                let control = try #require(find(identifier, in: hosting))
                let selector = NSSelectorFromString("accessibilityFrame")
                let implementation = try #require(control.method(for: selector))
                let frame = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(control, selector)
                #expect(frame.width > 0 && frame.height > 0 && window.frame.contains(frame), Comment(rawValue: "\(identifier): \(frame), window: \(window.frame)"))
            }
            #expect(find("orbiter-new-draft", in: hosting) == nil)
            #expect(find(addingExisting ? "orbiter-create" : "orbiter-associate", in: hosting) == nil)
            #expect(!service.isBusy)
            let button = try #require(find(actionID, in: hosting))
            let enabledSelector = NSSelectorFromString("isAccessibilityEnabled")
            let enabled = try #require(button.method(for: enabledSelector))
            #expect(unsafeBitCast(enabled, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(button, enabledSelector) == !addingExisting)
            if addingExisting {
                for identifier in draftFields {
                    #expect(find(identifier, in: hosting) == nil)
                }
            } else {
                let pressSelector = NSSelectorFromString("accessibilityPerformPress")
                let press = try #require(button.method(for: pressSelector))
                #expect(unsafeBitCast(press, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(button, pressSelector))
            }
            #expect(f.launches.count == 1 && f.writes.isEmpty)
            await gate.release()
            await refreshing.value
            if !addingExisting {
                for _ in 0..<100 {
                    if service.agents.contains(where: { $0.creation?.title == "Review" && $0.agentID != nil }) && !service.isBusy {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let created = try #require(service.agents.first { $0.creation?.title == "Review" })
                #expect(created.creation?.forkSource == (source == .fork ? existing : nil))
                #expect(created.creation?.directory == f.root.path)
                #expect(coordinator.localOrbieDrafts.draft(host: "local", conversation: created.id).text == "Review this project")
                #expect(f.launches.count == 2 && f.writes.isEmpty)
                try await Task.sleep(for: .milliseconds(100))
                hosting.layoutSubtreeIfNeeded()
                #expect(find("Open Orbiter Tab", in: hosting) != nil)
            } else {
                #expect(service.agents.isEmpty && service.draft.goal == "Review this project")
            }
            window.contentView = nil
            await registry.disable("codex")
            try await f.cleanup()
        }
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func unifiedChatSidebarSwitchesConversationsWithoutMovingDraftsOrSending(scheme: ColorScheme) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let f = try await AgentInteractionTestSupport()
            let orbie = await f.orbie()
            try await orbie.create(pluginID: "codex", providerID: nil)
            orbie.draft = "Show a compact conversation"
            await orbie.send()
            try await f.complete(#require(orbie.messages.last), answer: "This is the original Orbie reply.")
            await orbie.refresh(inspect: false)
            let orbiters = await f.orbiters()
            let id = try await f.startSavedBot(orbiters, title: "Research Orbiter", draft: "Research")
            try await orbiters.send(id)
            try await f.complete(#require(orbiters.messages.last), answer: "This is the selected Orbiter reply.")
            orbiters.draft = .init(title: "Legacy expert", goal: "Research", directory: f.root.path)
            let legacy = try await orbiters.create(pluginID: "codex", providerID: nil)
            try await orbiters.send(legacy)
            try await f.complete(#require(orbiters.messages.last), answer: "This is the earlier Agent reply.")
            await orbiters.refresh(inspect: false)
            orbie.draft = "Orbie private draft"
            orbiters.drafts[id] = "Orbiter private draft"
            let writes = f.writes
            let coordinator = AppCoordinator()
            coordinator.orbie = orbie
            coordinator.orbiters = orbiters
            coordinator.orbiePanel.markVisibleForTesting()
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_100, height: 780), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator).environment(\.colorScheme, scheme).environment(\.scenePhase, .active))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(300))
            let target = try #require(find("orbie-sidebar-\(id)", in: hosting))
            target.perform(NSSelectorFromString("accessibilityPerformPress"))
            for _ in 0..<100 {
                if (find("orbie-panel-draft", in: hosting) as? NSTextView)?.string == "Orbiter private draft" {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let expertEditor = try #require(find("orbie-panel-draft", in: hosting) as? NSTextView)
            #expect(expertEditor.string == "Orbiter private draft")
            func renderer(in view: NSView) -> WKWebView? {
                if let web = view as? WKWebView {
                    return web
                }
                return view.subviews.compactMap { renderer(in: $0) }.first
            }
            @MainActor
            func waitForReply(_ text: String) async throws -> WKWebView {
                for _ in 0..<200 {
                    if let web = renderer(in: hosting), (try? await web.callAsyncJavaScript("return document.body.textContent.includes(text)", arguments: ["text": text], in: nil, contentWorld: .page)) as? Bool == true {
                        return web
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                throw AgentWorkflowError("The selected reply did not render for \(coordinator.orbiePanel.selectedChatID ?? "Orbie").")
            }
            _ = try await waitForReply("This is the selected Orbiter reply.")
            let main = try #require(find("orbie-sidebar-orbie", in: hosting))
            main.perform(NSSelectorFromString("accessibilityPerformPress"))
            for _ in 0..<100 {
                if (find("orbie-panel-draft", in: hosting) as? NSTextView)?.string == "Orbie private draft" {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let mainEditor = try #require(find("orbie-panel-draft", in: hosting) as? NSTextView)
            #expect(mainEditor.string == "Orbie private draft")
            #expect(coordinator.localOrbieDrafts.draft(host: "local", conversation: id).text == "Orbiter private draft" && f.writes == writes)
            let web = try await waitForReply("This is the original Orbie reply.")
            let toggle = try #require(find("Toggle conversations", in: hosting))
            toggle.perform(NSSelectorFromString("accessibilityPerformPress"))
            try await Task.sleep(for: .milliseconds(80))
            #expect(renderer(in: hosting) === web && mainEditor.string == "Orbie private draft")
            toggle.perform(NSSelectorFromString("accessibilityPerformPress"))
            try await Task.sleep(for: .milliseconds(80))
            #expect(find("orbie-sidebar-\(legacy)", in: hosting) == nil)
            let creation = try #require(orbiters.record(forChatID: legacy)?.creation)
            coordinator.orbiePanel.selectedChatID = "creation/\(creation.id.uuidString)"
            _ = try await waitForReply("This is the earlier Agent reply.")
            #expect(coordinator.orbiePanel.selectedChatID == legacy)
            #expect(coordinator.localOrbieDrafts.draft(host: "local", conversation: id).text == "Orbiter private draft" && f.writes == writes)
            coordinator.orbiePanel.selectedChatID = nil
            let currentWeb = try await waitForReply("This is the original Orbie reply.")
            #expect(coordinator.localOrbieDrafts.draft(host: "local", conversation: "orbie").text == "Orbie private draft")
            if let evidence = ProcessInfo.processInfo.environment["CTRLX_ORBIE_UI_EVIDENCE"] {
                let registry = PluginRegistry()
                await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: f.root, stateDir: f.root, appVersion: "test", settings: Data(#"{"export_telemetry":false}"#.utf8), marketplaceSource: f.root))
                coordinator.pluginRegistry = registry
                let instance = try #require(orbie.instance)
                var pane = PaneState(paneId: instance.paneID, agentSession: .init(paneId: instance.paneID, pluginID: instance.pluginID, processRuntimeID: instance.processRuntimeID), workspaceIdentity: instance.workspacePane)
                pane.claudeSessionID = instance.conversationID
                coordinator.windowManager.setPaneStatesForPreview([pane])
                coordinator.agentModelDisplayCache.store(.init(runtimeID: instance.processRuntimeID, models: [.init(id: "test-model", name: "GPT-6.2-Sol", efforts: ["xhigh"], defaultEffort: "xhigh")], selection: .init(model: "test-model", effort: "xhigh"), unavailableReason: nil), for: .init(hostID: "local", pane: instance.workspacePane, pluginID: instance.pluginID, runtimeID: instance.processRuntimeID, conversationID: instance.conversationID))
                window.setContentSize(.init(width: 640, height: 680))
                hosting.layoutSubtreeIfNeeded()
                window.orderBack(nil)
                try await Task.sleep(for: .milliseconds(100))
                let model = try #require(find("Model and reasoning effort", in: hosting))
                model.perform(NSSelectorFromString("accessibilityPerformPress"))
                try await Task.sleep(for: .milliseconds(150))
                model.perform(NSSelectorFromString("accessibilityPerformPress"))
                try await Task.sleep(for: .milliseconds(150))
                hosting.layoutSubtreeIfNeeded()
                let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                let preview = try await currentWeb.takeSnapshot(configuration: nil)
                let composite = NSImage(size: hosting.bounds.size)
                composite.lockFocus()
                NSColor.windowBackgroundColor.setFill()
                hosting.bounds.fill()
                try NSImage(cgImage: #require(bitmap.cgImage), size: hosting.bounds.size).draw(in: hosting.bounds)
                var rect = hosting.convert(currentWeb.bounds, from: currentWeb)
                if hosting.isFlipped {
                    rect.origin.y = hosting.bounds.height - rect.maxY
                }
                preview.draw(in: rect)
                composite.unlockFocus()
                let tiff = try #require(composite.tiffRepresentation)
                let image = try #require(NSBitmapImageRep(data: tiff))
                try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: evidence).appendingPathComponent("unified-native-mac-\(scheme).png"))
            }
            f.workflowOccupied = true
            await orbie.refresh(inspect: false)
            for _ in 0..<100 where find("agent-chat-input-notice", in: hosting) == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            let input = try #require(find("orbie-panel-draft", in: hosting) as? ChatTextComposer.TextView)
            let enter = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            input.keyDown(with: enter)
            try await Task.sleep(for: .milliseconds(30))
            #expect(f.writes == writes && orbie.issue == nil && coordinator.localOrbieDrafts.draft(host: "local", conversation: "orbie").text == "Orbie private draft")
            coordinator.orbie = nil
            coordinator.orbiters = nil
            window.contentView = nil
            await orbie.saveDraft()
            await orbiters.saveDrafts()
            try await f.cleanup()
        }
    }

    @Test(arguments: [560.0, 640.0])
    func unifiedPanelKeepsDraftAndPrimaryActionsWithinItsWindow(width: Double) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-orbie-quick-ui-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostID = UUID()
            let workflows = AgentWorkflowService(store: AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID), scan: { _ in [] }, schedule: { _ in Issue.record("Showing a quick panel must not submit work") })
            let orbie = try OrbieService(store: .init(paths: .init(stateRootOverride: root.appendingPathComponent("state")), hostID: hostID), interaction: await AgentInteractionTestSupport.readOnly(root: root, hostID: hostID, workflows: workflows), launch: { _ in throw CancellationError() }, locateCreation: { _ in nil })
            await orbie.refresh()
            orbie.draft = "Keep this unsent message"
            let coordinator = AppCoordinator()
            coordinator.orbie = orbie
            coordinator.orbiePanel.markVisibleForTesting()
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: width, height: 680), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator).environment(\.scenePhase, .active))
            window.contentView = hosting
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(200))
            hosting.layoutSubtreeIfNeeded()
            for identifier in ["orbie-panel-switcher", "orbie-panel-actions", "orbie-panel-draft", "orbie-panel-send"] {
                let control = try #require(find(identifier, in: hosting))
                let selector = NSSelectorFromString("accessibilityFrame")
                let implementation = try #require(control.method(for: selector))
                let frame = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(control, selector)
                #expect(frame.width > 0 && frame.height > 0 && window.frame.contains(frame), Comment(rawValue: "\(identifier): \(frame), window: \(window.frame)"))
            }
            #expect(find("Full Conversation", in: hosting) == nil && find("orbie-panel-close", in: hosting) == nil)
            coordinator.orbiePanel.dismiss(restoreFocus: false)
            await orbie.saveDraft()
            #expect(coordinator.localOrbieDrafts.draft(host: "local", conversation: "orbie").text == "Keep this unsent message")
            #expect(try await workflows.snapshot().runs.isEmpty)
        }
    }

    @Test
    func panelControllerSwitchesBetweenLocalAndRemoteHostsAndPreservesConversation() {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[OrbieHotkeyClient.self] = .init(register: { _, _ in .init(cancel: { }) })
        } operation: {
            let settings = AppSettings()
            let controller = OrbiePanelController(settings: settings, enabled: { false })
            let remoteUUID = UUID()
            #expect(controller.selectedHostID == OrbiePanelController.localHostID)

            controller.showHost("remote-host-1", conversationID: "bot/watcher", expectedHostUUID: remoteUUID)
            #expect(controller.selectedHostID == "remote-host-1")
            #expect(controller.selectedChatID == "bot/watcher")
            #expect(controller.selectedExpectedHostUUID == remoteUUID)

            // Re-opening the same host without an explicit conversation preserves the active Orbiter.
            controller.showHost("remote-host-1", conversationID: nil, preserveConversationIfSameHost: true)
            #expect(controller.selectedHostID == "remote-host-1")
            #expect(controller.selectedChatID == "bot/watcher")

            // Switching back to local resets selectedChatID and clears expectedHostUUID.
            controller.showHost(OrbiePanelController.localHostID)
            #expect(controller.selectedHostID == OrbiePanelController.localHostID)
            #expect(controller.selectedChatID == nil)
            #expect(controller.selectedExpectedHostUUID == nil)

            // Disabled Orbiters surface a dedicated status instead of terminal recovery.
            #expect(OrbiePanelStatus.orbiterDisabled.title == "This Orbiter is disabled")
            #expect(!OrbiePanelStatus.orbiterDisabled.needsAttention)
        }
    }

    @Test("AC-5: Orbiter Fork preserves managed source account provider and hides redundant Current CLI configuration while keeping Source CLI configuration for unmanaged sources")
    func orbiterForkProviderPreservesManagedAccountAndHidesRedundantCLIConfig() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        @MainActor
        final class MenuCapture: NSObject {
            var titles: [String] = []
            @objc func opened(_ notification: Notification) {
                guard let menu = notification.object as? NSMenu else { return }
                titles = menu.items.map(\.title)
                Task { @MainActor in
                    menu.cancelTrackingWithoutAnimation()
                }
            }
        }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let f = try await AgentInteractionTestSupport()
            let pane = try f.create(UUID(), pluginID: "codex", title: "Existing conversation", directory: f.root.path)
            let service = await f.orbiters()
            let existing = try #require(service.instances.first { $0.workspacePane == pane })
            _ = try await service.associate(existing)

            let registry = PluginRegistry()
            await registry.enable("codex", host: MockPluginHost(), env: .init(
                pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                settings: Data(#"{"export_telemetry":false}"#.utf8), marketplaceSource: f.root
            ))
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: f.root)
            coordinator.pluginRegistry = registry
            defer { Task { await registry.disable("codex") } }

            // Case 1: Unmanaged source pane (no CTRLX_AGENT_PROVIDER_ID -> nil) keeps "Source CLI configuration".
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 740, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: MacOrbitersView(
                service: service, initialSource: .fork, requestedForkSource: existing
            ).environment(coordinator).environment(\.scenePhase, .active))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(150))
            hosting.layoutSubtreeIfNeeded()

            let capture = MenuCapture()
            NotificationCenter.default.addObserver(capture, selector: #selector(MenuCapture.opened(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
            defer { NotificationCenter.default.removeObserver(capture) }
            let picker = try #require(find("orbiter-provider", in: hosting))
            let pressSel = NSSelectorFromString("accessibilityPerformPress")
            let pressImp = try #require(picker.method(for: pressSel))
            _ = unsafeBitCast(pressImp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(picker, pressSel)
            for _ in 0..<25 where capture.titles.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(capture.titles.contains("Source CLI configuration"))
            #expect(!capture.titles.contains("Current CLI configuration"))

            // Case 2: Orbie created with explicit official provider ("openai") hides both CLI configuration options in Fork mode.
            let orbieRoot = f.root.appendingPathComponent("orbie-fork-provider", isDirectory: true)
            let orbieStore = OrbieStore(paths: CtrlxPaths(stateRootOverride: orbieRoot), hostID: f.hostID)
            let orbieService = OrbieService(
                store: orbieStore,
                interaction: f.interaction,
                recovery: nil,
                launch: { _ in fatalError("unused") },
                locateCreation: { _ in fatalError("unused") }
            )
            var createdOrbieRecord = OrbieRecord(hostID: f.hostID)
            createdOrbieRecord.enabled = true
            createdOrbieRecord.creation = .init(
                id: UUID(),
                pluginID: "codex",
                providerID: "openai",
                directory: f.root.path
            )
            try await orbieStore.save(createdOrbieRecord)
            await orbieService.refresh(inspect: false)
            coordinator.orbie = orbieService

            let window2 = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 740, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
            window2.isReleasedWhenClosed = false
            let hosting2 = NSHostingView(rootView: MacOrbitersView(
                service: service, initialSource: .fork, requestedForkSource: nil
            ).environment(coordinator).environment(\.scenePhase, .active))
            window2.contentView = hosting2
            window2.orderBack(nil)
            defer { window2.close() }
            try await Task.sleep(for: .milliseconds(150))
            hosting2.layoutSubtreeIfNeeded()

            let capture2 = MenuCapture()
            NotificationCenter.default.addObserver(capture2, selector: #selector(MenuCapture.opened(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
            defer { NotificationCenter.default.removeObserver(capture2) }
            let picker2 = try #require(find("orbiter-provider", in: hosting2))
            let pressImp2 = try #require(picker2.method(for: pressSel))
            _ = unsafeBitCast(pressImp2, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(picker2, pressSel)
            for _ in 0..<25 where capture2.titles.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(capture2.titles.contains("OpenAI (official login)"))
            #expect(!capture2.titles.contains("Current CLI configuration"))
            #expect(!capture2.titles.contains("Source CLI configuration"))
        }
    }

    private func find(_ identifier: String, in node: NSObject) -> NSObject? {
        for name in ["accessibilityIdentifier", "accessibilityLabel", "accessibilityValue"] {
            let selector = NSSelectorFromString(name)
            if node.responds(to: selector), node.perform(selector)?.takeUnretainedValue() as? String == identifier {
                return node
            }
        }
        let children = NSSelectorFromString("accessibilityChildren")
        if node.responds(to: children) {
            for child in node.perform(children)?.takeUnretainedValue() as? [NSObject] ?? [] {
                if let match = find(identifier, in: child) {
                    return match
                }
            }
        }
        return nil
    }
}

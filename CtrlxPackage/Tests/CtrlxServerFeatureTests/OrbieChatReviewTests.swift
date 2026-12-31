import CtrlxLoopbackTestSupport
import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import AppKit
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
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
struct OrbieChatReviewTests {
    @MainActor
    private struct LocalRichChatTestView: View {
        let messages: [AgentMessage]
        let title: String
        var orbiterID: String?
        var isLatestPage = true
        @Environment(AppCoordinator.self) private var coordinator

        private var instance: AgentWorkflowInstance? {
            if let orbiterID {
                return coordinator.orbiters?.record(forChatID: orbiterID).flatMap { coordinator.orbiters?.currentInstance($0) }
            }
            return coordinator.orbie?.instance
        }

        private var presented: [RichChatMessage] {
            let titles = Dictionary(uniqueKeysWithValues: (coordinator.orbiters?.agents ?? []).map { ($0.id, $0.title) })
            let waiting = coordinator.orbiters?.instances.filter { $0.readiness == .awaitingHuman } ?? []
            return messages.map { AgentMessagePresentation.make($0, agentTitles: titles, offersGiveToOrbie: orbiterID != nil, waitingForUser: waiting) }
        }

        var body: some View {
            let rows = presented
            RichChatConversation(
                messages: rows,
                title: title,
                onAction: { _, _ in },
                onReference: { _, _ in },
                imageLoader: { _, _ in throw CancellationError() },
                htmlLoader: { _, _ in throw CancellationError() },
                pendingStatus: .init(instance: instance)
            )
            .onAgentReplyRead(
                instance: instance,
                pane: instance.flatMap { coordinator.windowManager.paneStates[$0.paneID] },
                message: rows.last,
                isLatestPage: isLatestPage,
                perform: coordinator.acknowledgeLocalAgentReply
            )
        }
    }

    @Test(arguments: [false, true])
    func latestChatReplyClearsTheAgentTabAndGlobalCount(orbiter: Bool) async throws {
        try await withFixture { coordinator, f, orbie in
            let instance: AgentWorkflowInstance
            let messages: [AgentMessage]
            var id: String?
            if orbiter {
                let service = await f.orbiters()
                service.draft = .init(title: "Vocabulary", goal: "Collect words", directory: f.root.path)
                let createdID = try await service.create(pluginID: "codex", providerID: nil)
                id = createdID
                service.drafts[createdID] = "Read this reply"
                try await service.send(createdID)
                try await f.complete(#require(service.messages.last))
                await service.refresh()
                coordinator.orbiters = service
                instance = try #require(service.agents.first.flatMap { service.currentInstance($0) })
                messages = service.messages
            } else {
                orbie.draft = "Read this reply"
                await orbie.send()
                try await f.complete(#require(orbie.messages.last))
                await orbie.refresh()
                instance = try #require(orbie.instance)
                messages = orbie.messages
            }
            coordinator.windowManager.setPaneStatesForPreview([
                .init(
                    paneId: instance.paneID,
                    sessionName: "Orbie",
                    agentSession: .init(paneId: instance.paneID, pluginID: instance.pluginID, state: .doneWorking(summary: "Finished"), completionTurn: messages.last?.completionTurn),
                    claudeSessionID: instance.conversationID,
                    workspaceIdentity: instance.workspacePane
                ),
                .init(paneId: "%other", sessionName: "project", agentSession: .init(paneId: "%other", state: .doneWorking(summary: "Unread"))),
            ])
            @MainActor
            func content(latest: Bool) -> some View {
                LocalRichChatTestView(messages: messages, title: "Orbie", orbiterID: id, isLatestPage: latest)
                    .environment(coordinator).environment(\.scenePhase, .active)
            }
            let hosting = NSHostingView(rootView: content(latest: false)), window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            try await waitForReply("verified answer", in: hosting)
            #expect(coordinator.windowManager.paneStates[instance.paneID]?.agentSession?.needsAttention == true)
            hosting.rootView = content(latest: true)
            try await wait { coordinator.windowManager.paneStates[instance.paneID]?.agentSession?.state == .idle }
            #expect(Array(coordinator.windowManager.paneStates.values).pendingSessionCount == 1)
            #expect(coordinator.windowManager.paneStates["%other"]?.agentSession?.needsAttention == true)
        }
    }

    @Test(arguments: [false, true])
    func localPendingStatusTracksApprovalWithoutChangingMessages(orbiter: Bool) async throws {
        try await withFixture { coordinator, f, orbie in
            let service = await f.orbiters()
            var instance = try #require(orbie.instance)
            var orbiterID: String?
            if orbiter {
                service.draft = .init(title: "Expert", goal: "Review", directory: f.root.path)
                orbiterID = try await service.create(pluginID: "codex", providerID: nil)
                let record = try #require(service.agents.first)
                instance = try #require(service.currentInstance(record))
            }
            coordinator.orbiters = service
            var message = AgentMessage(instance: instance, text: "Pending work")
            message.status = .running
            let hosting = NSHostingView(rootView: LocalRichChatTestView(messages: [message], title: "Orbie", orbiterID: orbiterID).environment(coordinator))
            let window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            try await wait { self.webView(in: hosting) != nil }
            let web = try #require(webView(in: hosting))
            func waitForLabel(_ label: String) async throws {
                try await wait { (try? await web.callAsyncJavaScript("return document.querySelector('.activity-label')?.textContent===label", arguments: ["label": label], in: nil, contentWorld: .page)) as? Bool == true }
            }
            try await waitForLabel("Working…")
            let index = try #require(f.observations.firstIndex { $0.workspacePane == instance.workspacePane })
            f.observations[index].readiness = .awaitingHuman
            if orbiter {
                await service.refresh()
            } else {
                await orbie.refresh()
            }
            try await waitForLabel("Your input is needed in the Agent tab.")
            #expect(try await web.evaluateJavaScript("getComputedStyle(document.querySelector('.status-dots span')).animationName==='none'") as? Bool == true)
            f.observations[index].readiness = .busy
            if orbiter {
                await service.refresh()
            } else {
                await orbie.refresh()
            }
            try await waitForLabel("Working…")
            #expect(f.writes.isEmpty && message.issue == nil && message.answer == nil)
        }
    }

    @Test
    func resettingOrbieCannotApplyNewAgentApprovalToOldPendingMessages() async throws {
        try await withFixture { coordinator, f, orbie in
            orbie.draft = "Agent A work"
            await orbie.send()
            let oldMessage = try #require(orbie.messages.last)
            await orbie.resetBinding()
            try await orbie.create(pluginID: "codex", providerID: nil)
            orbie.draft = "Agent B work"
            await orbie.send()
            let current = try #require(orbie.instance)
            let index = try #require(f.observations.firstIndex { $0.workspacePane == current.workspacePane })
            f.observations[index].readiness = .awaitingHuman
            await orbie.refresh()
            try #require(orbie.historyPage.messages.count == 2 && orbie.historyPage.messages.allSatisfy(\.isPending))
            coordinator.agentRuntimeCatalog = f.catalog
            coordinator.agentMessages = f.interaction
            let response = try await coordinator.handleOrbieChat(.init(.snapshot(conversationID: "orbie", endingAt: nil), expectedHostID: f.hostID))
            let snapshot = try #require(response.snapshot)
            #expect(snapshot.messages[0].source == .init(oldMessage.instance))
            #expect(snapshot.messages[1].source == .init(current))
            let hosting = NSHostingView(rootView: LocalRichChatTestView(messages: orbie.historyPage.messages, title: "Orbie").environment(coordinator))
            let window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            try await wait { self.webView(in: hosting) != nil }
            let web = try #require(webView(in: hosting))
            try await wait { (try? await web.evaluateJavaScript("document.querySelectorAll('.pending-status .activity-label').length===2 && document.querySelector('article:first-child .activity-label')?.textContent==='Working…' && document.querySelector('article:last-child .activity-label')?.textContent==='Your input is needed in the Agent tab.'")) as? Bool == true }
            f.observations[index].readiness = .busy
            await orbie.refresh()
            try await wait { (try? await web.evaluateJavaScript("[...document.querySelectorAll('.pending-status .activity-label')].every(e=>e.textContent==='Working…')")) as? Bool == true }
            #expect(f.writes.count == 2 && orbie.historyPage.messages.first?.instance.agentID == oldMessage.agentID)
        }
    }

    @Test
    func remoteEmptyDraftsCannotShareUndo() async throws {
        try await withFixture { coordinator, _, _ in
            let manager = try await ViewerConnectionManager(), host = remoteHost
            let hostID = UUID()
            let endpoint = OrbieChatEndpoint(id: host.id, name: host.displayName, connected: { true }, supported: { true }) { request in
                guard case let .snapshot(id, _) = request.operation else { throw AgentWorkflowError("Unexpected mutation") }
                var snapshot = OrbieChatSnapshot(hostID: hostID)
                snapshot.conversationID = id
                snapshot.title = id
                snapshot.conversations = [.init(id: "orbie", title: "Orbie"), .init(id: "expert", title: "Expert")]
                var response = OrbieChatResponse(hostID: hostID)
                response.snapshot = snapshot
                return response
            }
            let hosting = NSHostingView(rootView: RemoteOrbieConversation(host: host, target: .init(pairID: host.id), manager: manager, endpoint: endpoint).environment(coordinator).environment(\.scenePhase, .active))
            let window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            let first = try await editor("remote-orbie-draft", in: hosting)
            first.insertText("Private A", replacementRange: .init(location: NSNotFound, length: 0))
            first.breakUndoCoalescing()
            first.setSelectedRange(.init(location: 0, length: first.string.utf16.count))
            first.deleteBackward(nil)
            first.breakUndoCoalescing()
            try #require(first.string.isEmpty && first.undoManager?.canUndo == true)
            try press(await control("orbie-sidebar-expert", in: hosting))
            try await wait { self.textView(in: hosting) !== first }
            let second = try await editor("remote-orbie-draft", in: hosting)
            second.undoManager?.undo()
            #expect(second.string.isEmpty && second.undoManager?.canUndo == false)
            second.insertText("Private B", replacementRange: .init(location: NSNotFound, length: 0))
            second.breakUndoCoalescing()
            try await Task.sleep(for: .milliseconds(80))
            second.undoManager?.undo()
            #expect(second.string.isEmpty)
            second.undoManager?.redo()
            #expect(second.string == "Private B")
            try press(await control("orbie-sidebar-orbie", in: hosting))
            try await wait { self.textView(in: hosting) !== second }
            let returned = try await editor("remote-orbie-draft", in: hosting)
            #expect(returned.string.isEmpty && returned.undoManager?.canUndo == false)
        }
    }

    @Test("Short Mac Orbie drafts align with Send and multiline drafts grow above it", arguments: [false, true])
    func composerAlignment(remote: Bool) async throws {
        try await withFixture { coordinator, f, _ in
            let content: AnyView
            if remote {
                let manager = try await ViewerConnectionManager(), host = remoteHost
                let endpoint = OrbieChatEndpoint(id: host.id, name: host.displayName, connected: { true }, supported: { true }) { request in
                    guard case .snapshot = request.operation else { throw AgentWorkflowError("Unexpected mutation") }
                    var response = OrbieChatResponse(hostID: f.hostID)
                    response.snapshot = OrbieChatSnapshot(hostID: f.hostID)
                    return response
                }
                content = AnyView(RemoteOrbieConversation(host: host, target: .init(pairID: host.id), manager: manager, endpoint: endpoint))
            } else {
                content = AnyView(MacOrbiePanelView())
            }
            let hosting = NSHostingView(rootView: content.environment(coordinator).environment(\.scenePhase, .active))
            let window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            let editor = try await editor(remote ? "remote-orbie-draft" : "orbie-panel-draft", in: hosting)
            let scroll = try #require(editor.enclosingScrollView)
            let send = try await control(remote ? "Send message" : "orbie-panel-send", in: hosting)
            let frameSelector = NSSelectorFromString("accessibilityFrame")
            let implementation = try #require(send.method(for: frameSelector))
            let frame = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)
            func editorFrame() -> CGRect {
                window.convertToScreen(scroll.convert(scroll.bounds, to: nil))
            }

            let emptyCenterOffset = editorFrame().midY - frame(send, frameSelector).midY
            #expect(abs(emptyCenterOffset) <= 1)
            editor.insertText("A short draft", replacementRange: .init(location: NSNotFound, length: 0))
            try await Task.sleep(for: .milliseconds(80))
            hosting.layoutSubtreeIfNeeded()
            let shortCenterOffset = editorFrame().midY - frame(send, frameSelector).midY
            #expect(abs(shortCenterOffset) <= 1)

            editor.insertText("First line\nSecond line\nThird line\nLast line", replacementRange: .init(location: 0, length: editor.string.utf16.count))
            try await wait { scroll.bounds.height > frame(send, frameSelector).height }
            let multilineBottomOffset = editorFrame().minY - frame(send, frameSelector).minY
            #expect(abs(multilineBottomOffset) <= 11)
        }
    }

    @Test(arguments: ["selected-management", "new-management", "alias-management", "other-management"])
    func managementPreservesTheUnifiedChatHistory(surface: String) async throws {
        try await withFixture { coordinator, f, _ in
            coordinator.agentRuntimeCatalog = f.catalog
            coordinator.agentMessages = f.interaction
            var service = await f.orbiters()
            service.draft = .init(title: "Expert", goal: "Investigate", directory: f.root.path)
            let id = try await service.create(pluginID: "codex", providerID: nil)
            var otherID: String?
            if surface == "other-management" {
                service.draft = .init(title: "Other", goal: "A different task", directory: f.root.path)
                otherID = try await service.create(pluginID: "codex", providerID: nil)
            }
            var index = try #require(service.index)
            for i in index.agents.indices {
                let instance = try #require(service.currentInstance(index.agents[i]))
                for number in 0..<20 {
                    var message = AgentMessage(instance: instance, text: "Question \(number)")
                    message.status = .succeeded
                    message.answer = "\(index.agents[i].title) Reply \(number)"
                    try await f.interaction.store.insert(message)
                    index.agents[i].messageIDs.append(message.id)
                }
            }
            try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(index)
            service = await f.orbiters()
            coordinator.orbiters = service
            await coordinator.configureLocalOrbieDrafts()
            coordinator.localOrbieDrafts.setText("A private draft", host: "local", conversation: id)
            coordinator.orbiePanel.selectedChatID = id
            let main = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator).environment(\.scenePhase, .active))
            let window = mount(main)
            defer { window.contentView = nil
                window.close()
            }
            _ = try await editor("orbie-panel-draft", in: main)
            let ids = try #require(service.agents.first?.messageIDs)
            try await waitForReply("Expert Reply 19", in: main)
            try press(await control("orbie-chat-earlier", in: main))
            try await waitForReply("Expert Reply 7", in: main)
            let savedCursor = coordinator.orbiePanel.pagination.cursor
            let writes = f.writes
            try #require(savedCursor == ids[7])
            if surface == "selected-management" {
                try press(await control("Manage Orbiters…", in: main))
                try await wait { !window.sheets.isEmpty }
                let sheet = try #require(window.sheets.first)
                _ = try await control("Expert", in: sheet)
                _ = try await control("Create Orbiter…", in: sheet)
                #expect(service.contacts.isEmpty && coordinator.orbiePanel.selectedChatID == id)
                try press(await control("Close", in: sheet))
                try await wait { window.sheets.isEmpty }
            } else if surface == "new-management" || surface == "alias-management" {
                let creation = try #require(service.agents.first?.creation)
                let selection = surface == "alias-management" ? "creation/\(creation.id.uuidString)" : nil
                let manager = NSHostingView(rootView: MacOrbitersView(service: service, initialSelection: selection).environment(coordinator).environment(\.scenePhase, .active))
                let managementWindow = mount(manager)
                defer { managementWindow.contentView = nil
                    managementWindow.close()
                }
                if selection != nil {
                    try await browseManagementHistory(managementWindow, title: "Expert")
                } else {
                    _ = try await control("orbiter-title", in: manager)
                }
                #expect(coordinator.orbiePanel.pagination.cursor == savedCursor)
            } else {
                let manager = try NSHostingView(rootView: MacOrbitersView(service: service, initialSelection: #require(otherID)).environment(coordinator).environment(\.scenePhase, .active))
                let managementWindow = mount(manager)
                defer { managementWindow.contentView = nil
                    managementWindow.close()
                }
                try await browseManagementHistory(managementWindow, title: "Other")
            }
            #expect(coordinator.orbiePanel.pagination.cursor == savedCursor)
            try await waitForReply("Expert Reply 7", in: main)
            #expect(self.find("orbie-panel-draft", in: main) != nil && f.writes == writes)
            #expect(coordinator.localOrbieDrafts.draft(host: "local", conversation: id).text == "A private draft" && coordinator.localOrbieDrafts.draft(host: "local", conversation: "orbie").text.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func unifiedChatPaginatesAndContinuesInPlace(orbiter: Bool) async throws {
        try await withFixture(nativeChat: true) { coordinator, f, original in
            let service = await f.orbiters()
            var selection: String?
            var instance = try #require(original.instance)
            if orbiter {
                service.draft = .init(title: "Expert", goal: "Investigate", directory: f.root.path)
                selection = try await service.create(pluginID: "codex", providerID: nil)
                let record = try #require(service.agents.first)
                instance = try #require(service.currentInstance(record))
            }
            var ids: [UUID] = []
            for number in 0..<20 {
                var message = AgentMessage(instance: instance, text: "Question \(number)")
                message.status = .succeeded
                message.answer = "History reply \(number)"
                try await f.interaction.store.insert(message)
                ids.append(message.id)
            }
            if orbiter {
                var index = try #require(service.index)
                index.agents[0].messageIDs = ids
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(index)
            } else {
                let store = OrbieStore(paths: f.paths, hostID: f.hostID)
                var record = try await store.load()
                record.messageIDs = ids
                try await store.save(record)
            }
            let orbie = await f.orbie(), orbiters = await f.orbiters()
            coordinator.orbie = orbie
            coordinator.orbiters = orbiters
            await coordinator.configureLocalOrbieDrafts()
            coordinator.orbiePanel.selectedChatID = selection
            let conversationKey = selection ?? OrbieChatWire.mainConversation
            coordinator.localOrbieDrafts.setText("Continue this conversation", host: "local", conversation: conversationKey)
            var hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator).environment(\.scenePhase, .active))
            let window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            try await waitForReply("History reply 19", in: hosting)
            try press(await control("orbie-chat-earlier", in: hosting))
            try await wait { coordinator.orbiePanel.pagination.cursor == ids[7] }
            try await waitForReply("History reply 7", in: hosting)
            let web = try #require(webView(in: hosting))
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel', {deltaY:-100})); window.scrollTo(0,0)")
            try await waitForReply("History reply 0", in: hosting)
            try press(await control("orbie-chat-newer", in: hosting))
            try await wait { coordinator.orbiePanel.pagination.cursor == nil }
            try await waitForReply("History reply 19", in: hosting)
            try press(await control("orbie-chat-earlier", in: hosting))
            try await wait { coordinator.orbiePanel.pagination.cursor == ids[7] }
            // A recreated presentation must not silently reset the panel's cursor.
            window.contentView = nil
            hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator).environment(\.scenePhase, .active))
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            window.orderBack(nil)
            try await waitForReply("History reply 7", in: hosting)
            #expect(coordinator.orbiePanel.pagination.cursor == ids[7] && f.writes.isEmpty && f.nativeWrites.isEmpty)
            #expect(textView(in: hosting)?.string == "Continue this conversation")
            try press(await control("orbie-chat-latest", in: hosting))
            try await wait { coordinator.orbiePanel.pagination.cursor == nil }
            try await waitForReply("History reply 19", in: hosting)
            try press(await control("orbie-chat-earlier", in: hosting))
            try await wait { coordinator.orbiePanel.pagination.cursor == ids[7] }
            try await waitForReply("History reply 7", in: hosting)
            try press(await control("orbie-panel-send", in: hosting))
            try await wait { f.nativeWrites.count == 1 && coordinator.orbiePanel.pagination.cursor == nil }
            try await waitForReply("Continue this conversation", in: hosting)
            try await wait { (try? await self.webView(in: hosting)?.evaluateJavaScript("window.scrollY + innerHeight >= document.documentElement.scrollHeight - 28")) as? Bool == true }
            #expect(textView(in: hosting)?.string.isEmpty == true && f.writes.isEmpty)
            window.contentView = nil
        }
    }

    @Test(arguments: [("busy", false), ("busy", true), ("replace", false), ("replace", true), ("switch", false), ("switch", true), ("newer", false), ("newer", true), ("alias", true), ("same-service", true)])
    func notificationWaitsForBusyHistoryAndHonorsLaterNavigation(_ scenario: (String, Bool)) async throws {
        let (mode, orbiter) = scenario
        try await withFixture { coordinator, f, original in
            let service = await f.orbiters()
            let id: String
            if mode == "alias" {
                service.draft = .init(title: "Expert", goal: "Investigate", directory: f.root.path)
                id = try await service.create(pluginID: "codex", providerID: nil)
            } else {
                id = try await f.startSavedBot(service, draft: "Investigate")
            }
            let expert = try #require(service.agents.first)
            let expertInstance = try #require(service.currentInstance(expert))
            var otherID: String?
            if mode == "same-service" {
                service.draft = .init(title: "Other", goal: "Investigate another task", directory: f.root.path)
                otherID = try await service.create(pluginID: "codex", providerID: nil)
            }
            let mainInstance = try #require(original.instance)
            let mainStore = OrbieStore(paths: f.paths, hostID: f.hostID)
            var saved = try await mainStore.load(), index = try #require(service.index)
            let expertIndex = try #require(index.agents.firstIndex { $0.id == id })
            for number in 0..<20 {
                for (isExpert, instance) in [(false, mainInstance), (true, expertInstance)] {
                    var message = AgentMessage(instance: instance, text: "\(isExpert ? "Expert" : "Orbie") question \(number)")
                    message.status = .succeeded
                    message.answer = "Verified reply \(number)"
                    try await f.interaction.store.insert(message)
                    if isExpert {
                        index.agents[expertIndex].messageIDs.append(message.id)
                    } else {
                        saved.messageIDs.append(message.id)
                    }
                }
            }
            if let otherID {
                let otherIndex = try #require(index.agents.firstIndex { $0.id == otherID })
                let otherInstance = try #require(service.currentInstance(index.agents[otherIndex]))
                for number in 0..<20 {
                    var message = AgentMessage(instance: otherInstance, text: "Other question \(number)")
                    message.status = .succeeded
                    message.answer = "Other verified reply \(number)"
                    try await f.interaction.store.insert(message)
                    index.agents[otherIndex].messageIDs.append(message.id)
                }
            }
            try await mainStore.save(saved)
            try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(index)
            let orbie = await f.orbie(), orbiters = await f.orbiters()
            coordinator.orbie = orbie
            coordinator.orbiters = orbiters
            await coordinator.configureLocalOrbieDrafts()
            let selection: String? = orbiter ? id : nil
            let otherSelection: String? = mode == "same-service" ? otherID : orbiter ? nil : id
            coordinator.orbiePanel.selectedChatID = selection
            coordinator.localOrbieDrafts.setText("Main private draft", host: "local", conversation: "orbie")
            coordinator.localOrbieDrafts.setText("Expert private draft", host: "local", conversation: id)
            if let otherID {
                coordinator.localOrbieDrafts.setText("Other private draft", host: "local", conversation: otherID)
            }
            @MainActor
            func busy(_ expert: Bool) -> Bool {
                expert ? orbiters.isBusy : orbie.isBusy
            }
            let hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator).environment(\.scenePhase, .active))
            let window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            try await waitForReply("Verified reply 19", in: hosting)
            try press(await control("orbie-chat-earlier", in: hosting))
            try await waitForReply("Verified reply 7", in: hosting)
            let requested: String?
            if mode == "alias" {
                let creation = try #require(expert.creation)
                requested = "creation/\(creation.id.uuidString)"
                try #require(orbiters.record(forChatID: requested ?? "") != nil)
            } else {
                requested = selection
            }
            coordinator.orbiePanel.requestConversation(requested)
            let first = coordinator.orbiePanel.navigationID
            if mode == "replace" {
                coordinator.orbiePanel.requestConversation(selection)
                #expect(coordinator.orbiePanel.navigationID != first)
            }
            if mode == "switch" || mode == "newer" {
                if mode == "switch" {
                    try press(await control("orbie-sidebar-\(otherSelection ?? "orbie")", in: hosting))
                } else {
                    coordinator.orbiePanel.requestConversation(otherSelection)
                }
                try await wait { coordinator.orbiePanel.selectedChatID == otherSelection && coordinator.orbiePanel.latestHistoryRequestID == nil }
                try await waitForReply("Verified reply 19", in: hosting)
                let earlier = try await control("orbie-chat-earlier", in: hosting)
                try await wait { self.enabled(earlier) && !busy(!orbiter) }
                try press(earlier)
                try await waitForReply("Verified reply 7", in: hosting)
            }
            if mode == "same-service" {
                coordinator.orbiePanel.requestConversation(otherSelection)
            }
            try await wait { !busy(orbiter) && coordinator.orbiePanel.latestHistoryRequestID == nil }
            if mode == "same-service" {
                try await wait { coordinator.orbiePanel.selectedChatID == otherSelection }
                try await waitForReply("Other verified reply 19", in: hosting)
                let earlier = try await control("orbie-chat-earlier", in: hosting)
                try await wait { self.enabled(earlier) && !busy(true) }
                try press(earlier)
                try await waitForReply("Other verified reply 7", in: hosting)
                #expect(coordinator.orbiePanel.selectedChatID == otherSelection)
                #expect(otherID.map { coordinator.localOrbieDrafts.draft(host: "local", conversation: $0).text } == "Other private draft")
            } else if mode == "switch" || mode == "newer" {
                #expect(coordinator.orbiePanel.selectedChatID == otherSelection)
                try await waitForReply("Verified reply 7", in: hosting)
            } else {
                try await waitForReply("Verified reply 19", in: hosting)
                #expect(coordinator.orbiePanel.selectedChatID == selection && coordinator.orbiePanel.pagination.cursor == nil)
            }
            #expect(f.writes.isEmpty && coordinator.localOrbieDrafts.draft(host: "local", conversation: "orbie").text == "Main private draft" && coordinator.localOrbieDrafts.draft(host: "local", conversation: id).text == "Expert private draft")
            window.contentView = nil
            await Task.yield()
        }
    }

    @Test(arguments: [false, true])
    func historyLoadReportsFailureAndSuccessfulRecovery(orbiter: Bool) async throws {
        try await withFixture { _, f, orbie in
            let cold = OrbieService(store: .init(paths: f.paths, hostID: f.hostID), interaction: f.interaction, launch: { _ in throw CancellationError() }, locateCreation: { _ in nil })
            let unavailable = await cold.loadHistory(endingAt: nil)
            #expect(!unavailable && cold.record == nil)
            let orbiters = await f.orbiters()
            orbiters.draft = .init(title: "Expert", goal: "Investigate", directory: f.root.path)
            orbiters.historyChatID = try await orbiters.create(pluginID: "codex", providerID: nil)
            let invalid = UUID()
            if orbiter {
                let wrongConversation = await orbiters.loadHistory(endingAt: nil, forAgentID: "another-conversation")
                #expect(!wrongConversation && !orbiters.isBusy && orbiters.issue == nil)
            }
            let failed = orbiter ? await orbiters.loadHistory(endingAt: invalid) : await orbie.loadHistory(endingAt: invalid)
            #expect(!failed && (orbiter ? orbiters.issue : orbie.issue) != nil)
            let loaded = orbiter ? await orbiters.loadHistory(endingAt: nil) : await orbie.loadHistory(endingAt: nil)
            #expect(loaded && (orbiter ? orbiters.issue : orbie.issue) == nil && f.writes.isEmpty)
        }
    }

    private actor HistoryScanGate {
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
    func failedReportRemainsVisibleWhileAnotherReplyIsPending() async throws {
        try await withFixture { coordinator, f, _ in
            let service = await f.orbiters()
            service.draft = .init(title: "Expert", goal: "Investigate", directory: f.root.path)
            let id = try await service.create(pluginID: "codex", providerID: nil)
            try await service.send(id)
            try await f.complete(#require(service.messages.last), answer: "A verified old reply")
            await service.refresh(inspect: false)
            service.drafts[id] = "Continue investigating"
            try await service.send(id)
            coordinator.orbiters = service
            service.historyChatID = id
            await service.refresh(inspect: false)
            let before = String(repeating: "x", count: 32_000)
            coordinator.localOrbieDrafts.setText(before, host: "local", conversation: "orbie")
            let writes = f.writes
            let record = try #require(service.agents.first)
            coordinator.orbiePanel.selectedChatID = id
            let hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator).environment(\.scenePhase, .active))
            let window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            try await wait {
                guard let web = self.webView(in: hosting) else { return false }
                return (try? await web.evaluateJavaScript("[...document.querySelectorAll('button')].some(b=>b.textContent.includes('Give to Orbie'))")) as? Bool == true
            }
            let web = try #require(webView(in: hosting))
            _ = try await web.evaluateJavaScript("[...document.querySelectorAll('button')].find(b=>b.textContent.includes('Give to Orbie')).click()")
            let error = "The Orbie draft is full. Send or shorten it before adding a reply."
            _ = try await control(error, in: hosting)
            #expect(coordinator.localOrbieDrafts.draft(host: "local", conversation: "orbie").text == before && f.writes == writes && coordinator.orbiePanel.selectedChatID == id)
            #expect(service.history(record).contains { $0.isPending })
        }
    }

    @Test(arguments: ["orbie", "orbiter", "remote", "orbiter-rebuild", "orbiter-management", "remote-unconfirmed"])
    func modelSwitchBlocksBothSendButtonAndReturn(surface: String) async throws {
        let isRemote = surface.hasPrefix("remote"), isOrbiter = surface.hasPrefix("orbiter")
        let unconfirmed = surface == "remote-unconfirmed"
        let sendRequests = LockIsolated(0)
        try await withFixture(nativeChat: true) { coordinator, f, orbie in
            var instance = try #require(orbie.instance)
            let service = await f.orbiters()
            var id = "orbie"
            if isOrbiter {
                id = try await f.startSavedBot(service, draft: "Investigate")
                let record = try #require(service.agents.first)
                instance = try #require(service.currentInstance(record))
                service.historyChatID = id
                await service.refresh(inspect: false)
            }
            coordinator.orbiters = service
            let models = modelSnapshot(instance)
            let hosting: NSHostingView<AnyView>
            if isRemote {
                let manager = try await ViewerConnectionManager(), host = remoteHost
                var snapshot = OrbieChatSnapshot(hostID: instance.hostID)
                snapshot.instance = instance
                snapshot.isBusy = false
                snapshot.enabled = true
                snapshot.hasCreation = true
                snapshot.creationID = orbie.record?.creation?.id
                snapshot.conversations = [.init(id: "orbie", title: "Orbie")]
                if unconfirmed {
                    let drafts = OrbieChatDrafts()
                    drafts.setText("Keep this draft", host: host.id, conversation: "orbie")
                    _ = try drafts.beginSend(host: host.id, snapshot: snapshot)
                }
                let endpoint = OrbieChatEndpoint(id: host.id, name: host.displayName, connected: { true }, supported: { true }) { request in
                    var response = OrbieChatResponse(hostID: instance.hostID)
                    if case .models = request.operation {
                        response.models = models
                    } else if case .snapshot = request.operation {
                        response.snapshot = snapshot
                    } else if case .receipt = request.operation {
                        // The first submission never reached the Host.
                    } else if case .send = request.operation {
                        sendRequests.withValue { $0 += 1 }
                    } else {
                        throw AgentWorkflowError("Unexpected chat request")
                    }
                    return response
                }
                hosting = NSHostingView(rootView: AnyView(RemoteOrbieConversation(host: host, target: .init(pairID: host.id), manager: manager, endpoint: endpoint).environment(coordinator).environment(\.scenePhase, .active)))
            } else {
                coordinator.orbiePanel.selectedChatID = isOrbiter ? id : nil
                hosting = NSHostingView(rootView: AnyView(MacOrbiePanelView().environment(coordinator).environment(\.scenePhase, .active)))
            }
            let window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            let editorID = isRemote ? "remote-orbie-draft" : "orbie-panel-draft"
            var composer = try await editor(editorID, in: hosting)
            composer.insertText("Keep this draft", replacementRange: .init(location: 0, length: composer.string.utf16.count))
            if unconfirmed {
                _ = try await control("Check", in: hosting)
                _ = try await control("Discard…", in: hosting)
                #expect(self.find("Retry", in: hosting) == nil)
                #expect(sendRequests.value == 0)
                return
            }
            try await wait { self.find("Send message", in: hosting).map(self.enabled) == true }
            _ = try await control("agent-chat-model", in: hosting)
            let switchTarget = AgentModelSwitches.Target(hostID: isRemote ? remoteHost.id : nil, instance: instance)
            #expect(coordinator.agentModelSwitches.begin(switchTarget))
            defer { coordinator.agentModelSwitches.end(switchTarget) }

            var managementWindow: NSWindow?
            defer { managementWindow?.contentView = nil
                managementWindow?.close()
            }
            if surface == "orbiter-management" {
                let manager = NSHostingView(rootView: MacOrbitersView(service: service, initialSelection: id).environment(coordinator).environment(\.scenePhase, .active))
                managementWindow = mount(manager)
                let send = try await control("orbiter-send", in: manager)
                try await wait { !self.enabled(send) }
                try press(send)
            }
            if surface == "orbiter-rebuild" {
                let previous = composer
                coordinator.localOrbieDrafts.setText("Other conversation draft", host: "local", conversation: "orbie")
                try press(await control("orbie-sidebar-orbie", in: hosting))
                try await wait { self.textView(in: hosting)?.string == "Other conversation draft" }
                try await wait { self.find("Send message", in: hosting).map(self.enabled) == true }
                try press(await control("orbie-sidebar-\(id)", in: hosting))
                try await wait { self.textView(in: hosting)?.string == "Keep this draft" }
                composer = try await editor("orbie-panel-draft", in: hosting)
                #expect(composer !== previous)
            }
            try await wait { self.find("Send message", in: hosting).map(self.enabled) == false }
            let send = try #require(find("Send message", in: hosting))
            #expect(!enabled(send))
            try press(send)
            let enter = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            composer.keyDown(with: enter)
            try await Task.sleep(for: .milliseconds(80))
            #expect(composer.string == "Keep this draft" && f.writes.isEmpty && f.nativeWrites.isEmpty && sendRequests.value == 0)

            coordinator.agentModelSwitches.end(switchTarget)
            try await wait { self.find("Send message", in: hosting).map(self.enabled) == true }
            #expect(composer.string == "Keep this draft")
            if let managementWindow {
                try await wait { self.find("orbiter-send", in: managementWindow).map(self.enabled) == true }
                try press(await control("orbiter-send", in: managementWindow))
                try await wait { f.nativeWrites.count == 1 && coordinator.localOrbieDrafts.draft(host: "local", conversation: id).text.isEmpty }
                #expect(f.writes.isEmpty)
            }
        }
    }

    @Test(arguments: [false, true], ["write", "read", "joined-read", "pinned-joined-read"])
    func hostRechecksPinnedModelReadsAndWrites(replaced: Bool, kind: String) async throws {
        let target = LockIsolated<AgentWorkflowInstance?>(nil), effort = LockIsolated("low"), writes = LockIsolated(0)
        let hold = LockIsolated(true), reading = LockIsolated(false)
        defer { hold.setValue(false) }
        let separator = String(PaneInfo.fieldSeparator)
        try await withDependencies {
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in target.value?.processRuntimeID }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in replaced ? "replacement" : target.value?.conversationID }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in replaced ? "replacement" : target.value?.conversationID }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                guard let instance = target.value else { throw AgentWorkflowError("Missing fixture identity") }
                if kind == "read", executable == "/bin/ps" {
                    reading.setValue(true)
                    while hold.value {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
                let output: String
                if executable == "/bin/ps" {
                    output = "99 1 zsh\n100 99 codex\n"
                } else if args.contains("list-panes") {
                    output = "\(instance.paneID)\(separator)99\(separator)\(instance.workingDirectory)\n"
                } else if args.first == "display-message" {
                    let identity = instance.workspacePane
                    output = [instance.paneID, "work", "0", "0", "codex", instance.workingDirectory, "80", "6", "1", "", "", "dev", "1", "", "", "", "@1", identity.serverID, identity.sessionID.uuidString, identity.windowID.uuidString, identity.paneID.uuidString, "$1", "0"].joined(separator: separator)
                } else if args.first == "if-shell" {
                    output = ["80", "6", "2", "1", "1", "1", "0", "codex"].joined(separator: separator) + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  Test Model \(effort.value) · /fixture\n\n\n"
                } else {
                    throw AgentWorkflowError("Unexpected model read")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, args, _, _, launch in
                #expect(args.contains { $0.contains("send-keys") })
                try await launch { writes.withValue { $0 += 1 } }
                effort.setValue("high")
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            try await withFixture { coordinator, f, orbie in
                f.observations[0].workspacePane.serverID = "1:1"
                await orbie.refresh()
                let instance = try #require(orbie.instance)
                target.setValue(instance)
                coordinator.agentRuntimeCatalog = f.catalog
                coordinator.agentMessages = f.interaction
                coordinator.tmuxService.workflowInputGate = f.gate
                let registry = PluginRegistry()
                coordinator.pluginRegistry = registry
                try await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: f.root, stateDir: f.root, appVersion: "test", settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)), marketplaceSource: f.root))
                var pane = paneState(instance)
                coordinator.windowManager.setPaneStatesForPreview([pane])
                let snapshot = AgentModelSnapshot(runtimeID: instance.processRuntimeID, models: [.init(id: "test-model", name: "Test Model", efforts: ["low", "high"], defaultEffort: "low", screenNames: ["Test Model"])], selection: .init(model: "test-model", effort: "low"), unavailableReason: nil)
                let read: Task<AgentModelSnapshot, Error>? = kind == "read" ? nil : Task {
                    try await coordinator.agentModelReads.read(paneID: instance.paneID, identity: instance.workspacePane, refresh: false, expectedConversationID: kind == "pinned-joined-read" ? instance.conversationID : nil) {
                        reading.setValue(true)
                        while hold.value {
                            try await Task.sleep(for: .milliseconds(10))
                        }
                        return kind == "joined-read"
                            ? AgentModelSnapshot(runtimeID: snapshot.runtimeID, models: snapshot.models, selection: .init(model: "other-conversation-model", effort: "low"), unavailableReason: nil)
                            : snapshot
                    }
                }
                defer { read?.cancel() }
                if kind != "read" {
                    try await wait { reading.value }
                }
                var requested = false
                let action = Task {
                    requested = true
                    return try await coordinator.handleOrbieChat(.init(
                        .models(conversationID: "orbie", refresh: false, selection: kind == "write" ? .init(model: "test-model", effort: "high") : nil, expectedSelection: snapshot.selection, runtimeID: instance.processRuntimeID),
                        expectedHostID: instance.hostID,
                        expectedInstance: instance,
                        expectedModelConversationID: kind == "write" ? instance.conversationID : nil
                    ))
                }
                try await wait { requested && (kind != "read" || reading.value) }
                if replaced {
                    pane.claudeSessionID = "replacement"
                }
                coordinator.windowManager.setPaneStatesForPreview([pane])
                coordinator.agentModelCatalogs[instance.paneID] = .init(runtimeID: instance.processRuntimeID, models: snapshot.models, pluginID: "codex", conversationID: pane.claudeSessionID)
                hold.setValue(false)
                _ = await read?.result
                let result = await action.result
                await registry.disable("codex")
                if replaced {
                    switch result {
                    case .success: Issue.record("A new conversation must reject the old model request")
                    case let .failure(error): #expect(error.localizedDescription.contains("The active conversation changed"))
                    }
                    #expect(writes.value == 0 && effort.value == "low")
                } else {
                    let response = try result.get()
                    #expect(response.models?.selection == .init(model: "test-model", effort: kind == "write" ? "high" : "low"))
                    #expect(writes.value == (kind == "write" ? 1 : 0))
                }
            }
        }
    }

    @Test("R07: Negotiated and legacy Orbie model writes missing expectedModelConversationID fail with zero writes while reads remain allowed", arguments: [true, false])
    func r07OrbieEndpointsRequireExplicitModelConversationIDOnWrites(negotiated: Bool) async throws {
        let target = LockIsolated<AgentWorkflowInstance?>(nil)
        let savedIdentity = LockIsolated<AgentSessionIdentity?>(nil)
        let writes = LockIsolated(0)
        let separator = String(PaneInfo.fieldSeparator)
        try await withDependencies {
            $0[AgentSessionIdentityClient.self].load = { _ in savedIdentity.value }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in target.value?.processRuntimeID }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in target.value?.conversationID }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in target.value?.conversationID }
            $0[AgentSessionIdentityClient.self].codexOwnsSession = { _, _, id in id == target.value?.conversationID }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/codex", arguments: [], version: "codex-cli 0.179.0")
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                guard let instance = target.value else { throw AgentWorkflowError("Missing fixture identity") }
                let output: String
                if executable == "/bin/ps" {
                    output = "99 1 zsh\n\(instance.processID) 99 codex\n"
                } else if args.contains("list-panes") {
                    output = "\(instance.paneID)\(separator)99\(separator)\(instance.workingDirectory)\n"
                } else if args.first == "display-message" {
                    let identity = instance.workspacePane
                    output = [instance.paneID, "work", "0", "0", "codex", instance.workingDirectory, "80", "6", "1", "", "", "dev", "1", "", "", "", "@1", identity.serverID, identity.sessionID.uuidString, identity.windowID.uuidString, identity.paneID.uuidString, "$1", "0"].joined(separator: separator)
                } else if args.first == "if-shell" {
                    output = ["80", "6", "2", "1", "1", "1", "0", "codex"].joined(separator: separator) + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  Test Model low · /fixture\n\n\n"
                } else {
                    throw AgentWorkflowError("Unexpected model read")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await launch { writes.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            try await withFixture { coordinator, f, orbie in
                f.observations[0].workspacePane.serverID = "1:1"
                await orbie.refresh()
                let instance = try #require(orbie.instance)
                target.setValue(instance)
                coordinator.agentRuntimeCatalog = f.catalog
                coordinator.agentMessages = f.interaction
                coordinator.tmuxService.workflowInputGate = f.gate
                let registry = PluginRegistry()
                coordinator.pluginRegistry = registry
                try await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: f.root, stateDir: f.root, appVersion: "test", settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)), marketplaceSource: f.root))
                defer { Task { await registry.disable("codex") } }
                let pane = PaneState(
                    paneId: instance.paneID,
                    sessionName: "work",
                    tmuxWindowId: "@1",
                    currentPath: instance.workingDirectory,
                    agentSession: .init(paneId: instance.paneID, pluginID: instance.pluginID, processRuntimeID: instance.processRuntimeID),
                    claudeSessionID: instance.conversationID,
                    workspaceIdentity: instance.workspacePane
                )
                let forkSource = try #require(AgentForkSource(pane: pane))
                savedIdentity.setValue(AgentSessionIdentity(
                    source: forkSource,
                    processID: String(instance.processID),
                    runtimeID: instance.processRuntimeID
                ))
                coordinator.windowManager.setPaneStatesForPreview([pane])
                let models = [AgentModelOption(id: "test-model", name: "Test Model", efforts: ["low", "high"], defaultEffort: "low", screenNames: ["Test Model"])]
                coordinator.agentModelCatalogs[instance.paneID] = .init(runtimeID: instance.processRuntimeID, models: models, pluginID: "codex", conversationID: instance.conversationID)

                let writeOp: ManageOrbieChat.Operation = negotiated
                    ? .chat(conversationID: "orbie", .models(refresh: false, selection: .init(model: "test-model", effort: "high"), expectedSelection: .init(model: "test-model", effort: "low"), runtimeID: instance.processRuntimeID))
                    : .models(conversationID: "orbie", refresh: false, selection: .init(model: "test-model", effort: "high"), expectedSelection: .init(model: "test-model", effort: "low"), runtimeID: instance.processRuntimeID)

                await #expect(throws: AgentModelError.self) {
                    try await coordinator.handleOrbieChat(.init(
                        writeOp,
                        expectedHostID: instance.hostID,
                        expectedCreationID: orbie.record?.creation?.id,
                        expectedInstance: instance,
                        chatProtocol: negotiated ? AgentChatWire.version : nil,
                        expectedModelConversationID: nil
                    ))
                }
                #expect(writes.value == 0)

                // Read-only request without expectedModelConversationID still succeeds.
                let readOp: ManageOrbieChat.Operation = negotiated
                    ? .chat(conversationID: "orbie", .models(refresh: false, selection: nil, expectedSelection: nil, runtimeID: instance.processRuntimeID))
                    : .models(conversationID: "orbie", refresh: false, selection: nil, expectedSelection: nil, runtimeID: instance.processRuntimeID)
                let readResponse = try await coordinator.handleOrbieChat(.init(
                    readOp,
                    expectedHostID: instance.hostID,
                    expectedCreationID: orbie.record?.creation?.id,
                    expectedInstance: instance,
                    chatProtocol: negotiated ? AgentChatWire.version : nil,
                    expectedModelConversationID: nil
                ))
                #expect(readResponse.models?.conversationID == instance.conversationID)
                #expect(writes.value == 0)
            }
        }
    }

    private func browseManagementHistory(_ window: NSWindow, title: String) async throws {
        let content = try #require(window.contentView)
        try await waitForReply("\(title) Reply 19", in: content)
        try press(await control("Earlier Messages", in: window))
        try await waitForReply("\(title) Reply 7", in: content)
        try press(await control("Newer Messages", in: window))
        try await waitForReply("\(title) Reply 19", in: content)
        try press(await control("Earlier Messages", in: window))
        try await waitForReply("\(title) Reply 7", in: content)
        try press(await control("Latest Messages", in: window))
        try await waitForReply("\(title) Reply 19", in: content)
    }

    private func waitForReply(_ text: String, in view: NSView, line: UInt = #line) async throws {
        do {
            try await wait(line: line) {
                guard let web = self.webView(in: view) else { return false }
                return (try? await web.callAsyncJavaScript("return document.body.textContent.includes(text)", arguments: ["text": text], in: nil, contentWorld: .page)) as? Bool == true
            }
        } catch {
            let web = webView(in: view)
            let state = try? await web?.evaluateJavaScript("JSON.stringify({y:scrollY,height:innerHeight,scroll:document.documentElement.scrollHeight,text:document.body.textContent.slice(-500)})")
            throw AgentWorkflowError("Reply \(text) did not render at line \(line). Window visible: \(view.window?.isVisible == true). \(String(describing: state))")
        }
    }

    private var remoteHost: PairedHost {
        .init(id: "review-host", hostName: "Remote Host", username: "test", partnerPublicKey: "", partnerPublicKeyId: "test")
    }

    private func modelSnapshot(_ instance: AgentWorkflowInstance) -> AgentModelSnapshot {
        .init(runtimeID: instance.processRuntimeID, models: ["Current", "Second"].map { .init(id: $0.lowercased(), name: $0, efforts: ["low", "high"], defaultEffort: "low") }, selection: .init(model: "current", effort: "low"), unavailableReason: nil)
    }

    private func paneState(_ instance: AgentWorkflowInstance) -> PaneState {
        var pane = PaneState(paneId: instance.paneID, agentSession: .init(paneId: instance.paneID, pluginID: instance.pluginID, processRuntimeID: instance.processRuntimeID), workspaceIdentity: instance.workspacePane)
        pane.claudeSessionID = instance.conversationID
        return pane
    }

    private func withFixture(nativeChat: Bool = false, _ body: @MainActor (AppCoordinator, AgentInteractionTestSupport, OrbieService) async throws -> Void) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let f = try await AgentInteractionTestSupport(nativeChat: nativeChat)
            let orbie = await f.orbie()
            try await orbie.create(pluginID: "codex", providerID: nil)
            let coordinator = AppCoordinator()
            coordinator.orbie = orbie
            coordinator.orbiePanel.markVisibleForTesting()
            let result: Result<Void, Error>
            do { try await body(coordinator, f, orbie)
                result = .success(())
            } catch { result = .failure(error) }
            // Closing a hosting view schedules its final draft save on MainActor.
            await Task.yield()
            try await wait { coordinator.orbie?.isBusy != true && coordinator.orbie?.isRefreshing != true && coordinator.orbiters?.isBusy != true }
            try await wait { !orbie.isBusy }
            await orbie.loadHistory(endingAt: nil)
            await Task.yield()
            try await wait { !orbie.isBusy }
            await coordinator.orbiters?.shutdown()
            coordinator.orbie = nil
            coordinator.orbiters = nil
            try await f.cleanup()
            try result.get()
        }
    }

    @Test(arguments: [true, false])
    func remoteRestoreCompletingAfterSwitchDoesNotResetNewConversationPagination(switched: Bool) async throws {
        try await withFixture { coordinator, f, _ in
            let manager = try await ViewerConnectionManager(), host = remoteHost
            let orbieCreationID = UUID()
            let expertOlder = UUID(), expertLatest = UUID()
            let orbieOlder = UUID(), orbieLatest = UUID()
            var restoreContinuation: CheckedContinuation<Void, Never>?
            var restoreStarted = false
            var restoreFinished = false

            let endpoint = OrbieChatEndpoint(id: host.id, name: host.displayName, connected: { true }, supported: { true }) { request in
                var response = OrbieChatResponse(hostID: f.hostID)
                switch request.operation {
                case let .snapshot(conversationID, endingAt):
                    var snap = OrbieChatSnapshot(hostID: f.hostID)
                    snap.conversationID = conversationID
                    snap.title = conversationID == "orbie" ? "Orbie" : "Expert"
                    snap.enabled = true
                    snap.hasCreation = true
                    snap.creationID = orbieCreationID
                    snap.conversations = [.init(id: "orbie", title: "Orbie"), .init(id: "expert", title: "Expert")]
                    if conversationID == "orbie" {
                        snap.canRestore = !restoreFinished
                        if endingAt == orbieOlder {
                            snap.messages = [.init(id: orbieOlder, text: "O1", answer: "Orbie older page")]
                            snap.newerPageStartID = orbieLatest
                        } else {
                            snap.messages = [.init(id: orbieLatest, text: "O2", answer: "Orbie latest page")]
                            snap.olderPageEndID = orbieOlder
                        }
                    } else {
                        if endingAt == expertOlder {
                            snap.messages = [.init(id: expertOlder, text: "E1", answer: "Expert older page")]
                            snap.newerPageStartID = expertLatest
                        } else {
                            snap.messages = [.init(id: expertLatest, text: "E2", answer: "Expert latest page")]
                            snap.olderPageEndID = expertOlder
                        }
                    }
                    response.snapshot = snap
                case .restore:
                    restoreStarted = true
                    await withCheckedContinuation { continuation in
                        restoreContinuation = continuation
                    }
                    restoreFinished = true
                default:
                    throw AgentWorkflowError("Unexpected request")
                }
                return response
            }
            let hosting = NSHostingView(rootView: RemoteOrbieConversation(host: host, target: .init(pairID: host.id), manager: manager, endpoint: endpoint).environment(coordinator).environment(\.scenePhase, .active))
            let window = mount(hosting)
            defer {
                restoreContinuation?.resume()
                window.contentView = nil
                window.close()
            }
            try await waitForReply("Orbie latest page", in: hosting)
            if !switched {
                try press(await control("orbie-chat-earlier", in: hosting))
                try await waitForReply("Orbie older page", in: hosting)
            }
            try press(await control("Restore", in: hosting))
            try await wait { restoreStarted }
            if switched {
                try press(await control("orbie-sidebar-expert", in: hosting))
                try await waitForReply("Expert latest page", in: hosting)
                try press(await control("orbie-chat-earlier", in: hosting))
                try await waitForReply("Expert older page", in: hosting)
            }
            let cont = try #require(restoreContinuation)
            restoreContinuation = nil
            cont.resume()
            try await wait { restoreFinished }
            if switched {
                try await Task.sleep(for: .milliseconds(250))
                try await waitForReply("Expert older page", in: hosting)
            } else {
                try await waitForReply("Orbie latest page", in: hosting)
            }
        }
    }

    @Test
    func idleSavedBotPreparesAndSendsThroughUnifiedChatPanel() async throws {
        try await withFixture(nativeChat: true) { coordinator, f, _ in
            coordinator.agentRuntimeCatalog = f.catalog
            coordinator.agentMessages = f.interaction
            let service = await f.orbiters()
            var bot = OrbiterBot()
            bot.name = "Release Watcher"
            bot.directory = f.root.path
            bot.instructions = "Check stable releases"
            let record = try await service.saveBot(bot)
            #expect(f.launches.count == 1)
            coordinator.orbiters = service
            await coordinator.configureLocalOrbieDrafts()
            coordinator.orbiePanel.selectedChatID = record.id
            let hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator).environment(\.scenePhase, .active))
            let window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            let composer = try await editor("orbie-panel-draft", in: hosting)
            composer.insertText("Check latest release", replacementRange: .init(location: 0, length: composer.string.utf16.count))
            try await wait { self.find("orbie-panel-send", in: hosting).map(self.enabled) == true }
            #expect(f.launches.count == 1 && f.nativeWrites.isEmpty)
            try press(await control("orbie-panel-send", in: hosting))
            try await wait { f.launches.count == 2 && f.nativeWrites.count == 1 }
            try await wait { coordinator.localOrbieDrafts.draft(host: "local", conversation: record.id).text.isEmpty }
            let sentID = try #require(service.record(forChatID: record.id)?.messageIDs.last)
            let sent = try #require(try await f.interaction.store.message(sentID))
            try await f.complete(sent, answer: "All releases are current.")
            try await waitForReply("All releases are current.", in: hosting)
            window.contentView = nil
        }
    }

    private func mount(_ view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        window.orderBack(nil)
        return window
    }

    private func editor(_ id: String, in view: NSObject) async throws -> ChatTextComposer.TextView {
        try #require(try await control(id, in: view) as? ChatTextComposer.TextView)
    }

    private func control(_ id: String, in view: NSObject) async throws -> NSObject {
        do { try await wait { self.find(id, in: view) != nil } }
        catch { throw AgentWorkflowError("Missing control: \(id)") }
        return try #require(find(id, in: view))
    }

    private func find(_ id: String, in node: NSObject) -> NSObject? {
        for name in ["accessibilityIdentifier", "accessibilityLabel", "accessibilityValue"] {
            let selector = NSSelectorFromString(name)
            if node.responds(to: selector), node.perform(selector)?.takeUnretainedValue() as? String == id {
                return node
            }
        }
        let children = NSSelectorFromString("accessibilityChildren")
        if node.responds(to: children) {
            for child in node.perform(children)?.takeUnretainedValue() as? [NSObject] ?? [] {
                if let found = find(id, in: child) {
                    return found
                }
            }
        }
        return nil
    }

    @MainActor
    final private class ModelMenuSelection: NSObject {
        var selected = false
        @objc
        func opened(_ notification: Notification) {
            guard let menu = notification.object as? NSMenu else { return }
            if let index = menu.items.firstIndex(where: { $0.title == "Second" }) {
                selected = true
                menu.performActionForItem(at: index)
            }
            menu.cancelTracking()
        }
    }

    private func textView(in view: NSView) -> ChatTextComposer.TextView? {
        if let view = view as? ChatTextComposer.TextView {
            return view
        }
        return view.subviews.compactMap { textView(in: $0) }.first
    }

    private func webView(in view: NSView) -> WKWebView? {
        if let web = view as? WKWebView {
            return web
        }
        return view.subviews.compactMap { webView(in: $0) }.first
    }

    private func press(_ node: NSObject) throws {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        let implementation = try #require(node.method(for: selector))
        _ = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
    }

    private func enabled(_ node: NSObject) -> Bool {
        let selector = NSSelectorFromString("isAccessibilityEnabled")
        guard let implementation = node.method(for: selector) else { return false }
        return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
    }

    private func wait(line: UInt = #line, _ condition: @MainActor () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if try await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw AgentWorkflowError("The review regression did not reach its expected UI state at line \(line).")
    }
}

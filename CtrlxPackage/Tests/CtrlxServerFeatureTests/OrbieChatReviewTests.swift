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
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct OrbieChatReviewTests {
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
                OrbieConversationView(messages: messages, title: "Orbie", orbiterID: id, onStop: { _ in }, isLatestPage: latest)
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
            let hosting = NSHostingView(rootView: OrbieConversationView(messages: [message], title: "Orbie", orbiterID: orbiterID, onStop: { _ in }).environment(coordinator))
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
            let hosting = NSHostingView(rootView: OrbieConversationView(messages: orbie.historyPage.messages, title: "Orbie", onStop: { _ in }).environment(coordinator))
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
            let hosting = NSHostingView(rootView: RemoteOrbieConversation(host: host, target: .init(pairID: host.id), manager: manager, endpoint: endpoint).environment(coordinator))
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
            let hosting = NSHostingView(rootView: content.environment(coordinator))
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
            #expect(abs(multilineBottomOffset) <= 3)
        }
    }

    @Test(arguments: ["selected-management", "new-management", "alias-management", "other-management"])
    func managementPreservesTheUnifiedChatHistory(surface: String) async throws {
        try await withFixture { coordinator, f, orbie in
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
                for number in 0..<106 {
                    var message = AgentMessage(instance: instance, text: "Question \(number)")
                    message.status = .succeeded
                    message.answer = "\(index.agents[i].title) Reply \(number)"
                    try await f.interaction.store.insert(message)
                    index.agents[i].messageIDs.append(message.id)
                }
            }
            try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(index)
            service = await f.orbiters()
            service.drafts[id] = "A private draft"
            coordinator.orbiters = service
            coordinator.orbiePanel.selectedAgentID = id
            let main = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator))
            let window = mount(main)
            defer { window.contentView = nil
                window.close()
            }
            _ = try await editor("orbie-panel-draft", in: main)
            let ids = try #require(service.agents.first?.messageIDs)
            try await wait { service.historyAgentID == id && service.historyPage.messages.last?.id == ids.last && !service.isBusy }
            await service.loadHistory(endingAt: ids[102])
            let page = service.historyPage, writes = f.writes
            try #require(page.olderPageEndID != nil && page.newerPageEndID != nil)
            if surface == "selected-management" {
                try press(await control("Manage Orbiters…", in: main))
                try await wait { !window.sheets.isEmpty }
                let sheet = try #require(window.sheets.first)
                _ = try await control("Expert", in: sheet)
                _ = try await control("Create Orbiter…", in: sheet)
                #expect(service.contacts.isEmpty && coordinator.orbiePanel.selectedAgentID == id)
                try press(await control("Close", in: sheet))
                try await wait { window.sheets.isEmpty }
            } else if surface == "new-management" || surface == "alias-management" {
                let creation = try #require(service.agents.first?.creation)
                let selection = surface == "alias-management" ? "creation/\(creation.id.uuidString)" : nil
                let manager = NSHostingView(rootView: MacOrbitersView(service: service, initialSelection: selection).environment(coordinator))
                let managementWindow = mount(manager)
                defer { managementWindow.contentView = nil
                    managementWindow.close()
                }
                if selection != nil {
                    try await browseManagementHistory(managementWindow, title: "Expert")
                } else {
                    _ = try await control("orbiter-title", in: manager)
                }
                #expect(service.historyAgentID == id && service.historyPage.messages == page.messages && service.historyPage.olderPageEndID == page.olderPageEndID && service.historyPage.newerPageEndID == page.newerPageEndID)
            } else {
                let manager = try NSHostingView(rootView: MacOrbitersView(service: service, initialSelection: #require(otherID)).environment(coordinator))
                let managementWindow = mount(manager)
                defer { managementWindow.contentView = nil
                    managementWindow.close()
                }
                try await browseManagementHistory(managementWindow, title: "Other")
            }
            #expect(service.historyAgentID == id && service.historyPage.messages == page.messages && service.historyPage.olderPageEndID == page.olderPageEndID && service.historyPage.newerPageEndID == page.newerPageEndID)
            try await waitForReply("Expert Reply 102", in: main)
            #expect(self.find("orbie-panel-draft", in: main) != nil && f.writes == writes)
            #expect(service.drafts[id] == "A private draft" && orbie.draft.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func unifiedChatPaginatesAndContinuesInPlace(orbiter: Bool) async throws {
        try await withFixture { coordinator, f, original in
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
            for number in 0..<106 {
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
            coordinator.orbiePanel.selectedAgentID = selection
            if let selection {
                orbiters.drafts[selection] = "Continue this conversation"
            } else {
                orbie.draft = "Continue this conversation"
            }
            @MainActor
            func page() -> AgentMessagePage {
                orbiter ? orbiters.historyPage : orbie.historyPage
            }
            var hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator))
            let window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            try await wait { page().messages.last?.id == ids.last && page().messages.count == 100 }
            try press(await control("orbie-chat-earlier", in: hosting))
            try await wait { page().messages.last?.id == ids[5] && page().messages.count == 6 }
            try await waitForReply("History reply 5", in: hosting)
            let web = try #require(webView(in: hosting))
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel', {deltaY:-100})); window.scrollTo(0,0)")
            try await waitForReply("History reply 0", in: hosting)
            #expect(page().olderPageEndID == nil && page().newerPageEndID == ids.last)
            try press(await control("orbie-chat-newer", in: hosting))
            try await wait { page().messages.last?.id == ids.last && page().newerPageEndID == nil }
            try press(await control("orbie-chat-earlier", in: hosting))
            try await wait { page().messages.last?.id == ids[5] }
            let historicalIDs = page().messages.map(\.id)
            // A recreated presentation must not silently reset the service's cursor.
            window.contentView = nil
            hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator))
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            window.orderBack(nil)
            try await waitForReply("History reply 5", in: hosting)
            #expect(page().messages.map(\.id) == historicalIDs && f.writes.isEmpty)
            #expect(textView(in: hosting)?.string == "Continue this conversation")
            try press(await control("orbie-chat-latest", in: hosting))
            try await wait { page().messages.last?.id == ids.last && page().newerPageEndID == nil }
            try press(await control("orbie-chat-earlier", in: hosting))
            try await wait { page().messages.last?.id == ids[5] }
            try press(await control("orbie-panel-send", in: hosting))
            try await wait { f.writes.count == 1 && page().messages.last?.text == "Continue this conversation" && page().newerPageEndID == nil }
            try await waitForReply("Continue this conversation", in: hosting)
            try await wait { (try? await self.webView(in: hosting)?.evaluateJavaScript("window.scrollY + innerHeight >= document.documentElement.scrollHeight - 28")) as? Bool == true }
            #expect(textView(in: hosting)?.string.isEmpty == true)
            #expect(page().messages.last?.instance.matchesConversation(instance) == true)
            window.contentView = nil
            await orbie.saveDraft()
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
            for number in 0..<106 {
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
                for number in 0..<106 {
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
            let selection: String? = orbiter ? id : nil
            let otherSelection: String? = mode == "same-service" ? otherID : orbiter ? nil : id
            coordinator.orbiePanel.selectedAgentID = selection
            orbie.draft = "Main private draft"
            orbiters.drafts[id] = "Expert private draft"
            if let otherID {
                orbiters.drafts[otherID] = "Other private draft"
            }
            @MainActor
            func page(_ expert: Bool) -> AgentMessagePage {
                expert ? orbiters.historyPage : orbie.historyPage
            }
            @MainActor
            func busy(_ expert: Bool) -> Bool {
                expert ? orbiters.isBusy : orbie.isBusy
            }
            @MainActor
            func refresh(_ expert: Bool, inspect: Bool) async {
                if expert {
                    await orbiters.refresh(inspect: inspect)
                } else {
                    await orbie.refresh(inspect: inspect)
                }
            }
            let hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator))
            let window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            try await wait { page(orbiter).messages.count == 100 && !busy(orbiter) }
            if mode == "replace" {
                try press(await control("orbie-chat-earlier", in: hosting))
                try await wait { page(orbiter).messages.count == 6 && !busy(orbiter) }
            }
            let gate = HistoryScanGate()
            f.beforeScan = { await gate.wait() }
            let refreshing = Task {
                while !Task.isCancelled {
                    await refresh(orbiter, inspect: true)
                    if await gate.started {
                        return
                    }
                    do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                }
            }
            defer { f.beforeScan = nil
                refreshing.cancel()
                Task { await gate.release()
                    await refreshing.value
                }
            }
            try await wait { await gate.started }
            if mode != "replace" {
                try press(await control("orbie-chat-earlier", in: hosting))
                try await wait { busy(orbiter) }
                let accepted = orbiter ? await orbiters.loadHistory(endingAt: nil) : await orbie.loadHistory(endingAt: nil)
                #expect(!accepted)
            }
            // Exercise notification navigation without bringing a fixture window to the user's display.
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
            try await wait { busy(orbiter) }
            try await Task.sleep(for: .milliseconds(100))
            #expect(coordinator.orbiePanel.latestHistoryRequestID == first)
            if mode == "replace" {
                coordinator.orbiePanel.requestConversation(selection)
                #expect(coordinator.orbiePanel.navigationID != first)
                try await Task.sleep(for: .milliseconds(100))
                #expect(coordinator.orbiePanel.latestHistoryRequestID == coordinator.orbiePanel.navigationID)
            }
            if mode == "switch" || mode == "newer" {
                if mode == "switch" {
                    try press(await control("orbie-sidebar-\(otherSelection ?? "orbie")", in: hosting))
                } else {
                    coordinator.orbiePanel.requestConversation(otherSelection)
                }
                try await wait { coordinator.orbiePanel.selectedAgentID == otherSelection && page(!orbiter).messages.count == 100 && coordinator.orbiePanel.latestHistoryRequestID == nil }
                let earlier = try await control("orbie-chat-earlier", in: hosting)
                try await wait { self.enabled(earlier) && !busy(!orbiter) }
                try press(earlier)
                try await wait { page(!orbiter).messages.count == 6 && !busy(!orbiter) }
            }
            if mode == "same-service" {
                coordinator.orbiePanel.requestConversation(otherSelection)
                try await Task.sleep(for: .milliseconds(100))
                #expect(coordinator.orbiePanel.latestHistoryRequestID == coordinator.orbiePanel.navigationID)
            }
            await gate.release()
            await refreshing.value
            f.beforeScan = nil
            try await wait { !busy(orbiter) && coordinator.orbiePanel.latestHistoryRequestID == nil }
            if mode == "same-service" {
                try await wait { orbiters.historyAgentID == otherSelection && page(true).messages.last?.text == "Other question 105" }
                try await waitForReply("Other verified reply 105", in: hosting)
                let earlier = try await control("orbie-chat-earlier", in: hosting)
                try await wait { self.enabled(earlier) && !busy(true) }
                try press(earlier)
                try await wait { page(true).messages.last?.text == "Other question 5" && !busy(true) }
                await refresh(true, inspect: false)
                #expect(coordinator.orbiePanel.selectedAgentID == otherSelection && page(true).messages.count == 6)
                #expect(otherID.flatMap { orbiters.drafts[$0] } == "Other private draft")
            } else if mode == "switch" || mode == "newer" {
                await refresh(!orbiter, inspect: false)
                #expect(coordinator.orbiePanel.selectedAgentID == otherSelection && page(!orbiter).messages.count == 6)
                try await waitForReply("Verified reply 5", in: hosting)
            } else {
                try await wait { page(orbiter).messages.last?.text == "\(orbiter ? "Expert" : "Orbie") question 105" && page(orbiter).newerPageEndID == nil }
                await refresh(orbiter, inspect: false)
                try await waitForReply("Verified reply 105", in: hosting)
                #expect(coordinator.orbiePanel.selectedAgentID == selection && page(orbiter).newerPageEndID == nil)
            }
            #expect(f.writes.isEmpty && orbie.draft == "Main private draft" && orbiters.drafts[id] == "Expert private draft")
            window.contentView = nil
            await Task.yield()
            await orbie.saveDraft()
            await orbiters.saveDrafts()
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
            orbiters.historyAgentID = try await orbiters.create(pluginID: "codex", providerID: nil)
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
        try await withFixture { coordinator, f, orbie in
            let service = await f.orbiters()
            service.draft = .init(title: "Expert", goal: "Investigate", directory: f.root.path)
            let id = try await service.create(pluginID: "codex", providerID: nil)
            try await service.send(id)
            try await f.complete(#require(service.messages.last), answer: "A verified old reply")
            await service.refresh(inspect: false)
            service.drafts[id] = "Continue investigating"
            try await service.send(id)
            coordinator.orbiters = service
            service.historyAgentID = id
            await service.refresh(inspect: false)
            orbie.draft = String(repeating: "x", count: 32_000)
            let before = orbie.draft, writes = f.writes
            let record = try #require(service.agents.first)
            coordinator.orbiePanel.selectedAgentID = id
            let hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator))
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
            #expect(orbie.draft == before && f.writes == writes && coordinator.orbiePanel.selectedAgentID == id)
            #expect(service.history(record).contains { $0.isPending })
        }
    }

    @Test(arguments: ["orbie", "orbiter", "remote", "orbiter-rebuild", "orbiter-management", "remote-retry"])
    func modelSwitchBlocksBothSendButtonAndReturn(surface: String) async throws {
        let isRemote = surface.hasPrefix("remote"), isOrbiter = surface.hasPrefix("orbiter")
        let retry = surface == "remote-retry"
        let hold = LockIsolated(true), sendRequests = LockIsolated(0)
        defer { hold.setValue(false) }
        try await withDependencies {
            $0[ProcessRunner.self].run = { _, _, _, _ in throw AgentWorkflowError("Model process unavailable in the UI fixture") }
        } operation: {
            try await withFixture { coordinator, f, orbie in
                var instance = try #require(orbie.instance)
                let service = await f.orbiters()
                var id = "orbie"
                if isOrbiter {
                    id = try await f.startSavedBot(service, draft: "Investigate")
                    let record = try #require(service.agents.first)
                    instance = try #require(service.currentInstance(record))
                    service.historyAgentID = id
                    await service.refresh(inspect: false)
                }
                coordinator.orbiters = service
                let registry = PluginRegistry()
                coordinator.pluginRegistry = registry
                try await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: f.root, stateDir: f.root, appVersion: "test", settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)), marketplaceSource: f.root))
                let models = modelSnapshot(instance)
                let pane = paneState(instance)
                coordinator.windowManager.setPaneStatesForPreview([pane])
                let key = AgentModelDisplayCache.Key(hostID: isRemote ? remoteHost.id : "local", pane: instance.workspacePane, pluginID: instance.pluginID, runtimeID: instance.processRuntimeID, conversationID: instance.conversationID)
                coordinator.agentModelDisplayCache.store(models, for: key)
                let reading = LockIsolated(false)
                let read = Task {
                    try await coordinator.agentModelReads.read(paneID: instance.paneID, identity: instance.workspacePane, refresh: false, expectedConversationID: instance.conversationID) {
                        reading.setValue(true)
                        while hold.value {
                            try await Task.sleep(for: .milliseconds(10))
                        }
                        return models
                    }
                }
                defer { read.cancel() }
                try await wait { reading.value }
                let hosting: NSHostingView<AnyView>
                var retryID: UUID?
                if isRemote {
                    let manager = try await ViewerConnectionManager(), host = remoteHost
                    var snapshot = OrbieChatSnapshot(hostID: instance.hostID)
                    snapshot.instance = instance
                    snapshot.isBusy = false
                    snapshot.enabled = true
                    snapshot.hasCreation = true
                    snapshot.creationID = orbie.record?.creation?.id
                    snapshot.conversations = [.init(id: "orbie", title: "Orbie")]
                    if retry {
                        let drafts = OrbieChatDrafts()
                        drafts.setText("Keep this draft", host: host.id, conversation: "orbie")
                        retryID = try drafts.beginSend(host: host.id, snapshot: snapshot).id
                    }
                    let endpoint = OrbieChatEndpoint(id: host.id, name: host.displayName, connected: { true }, supported: { true }) { request in
                        var response = OrbieChatResponse(hostID: instance.hostID)
                        if case let .models(conversation, _, selection, _, _) = request.operation {
                            #expect(conversation == "orbie" && request.expectedInstance == instance)
                            if let selection {
                                while hold.value {
                                    try await Task.sleep(for: .milliseconds(10))
                                }
                                response.models = .init(runtimeID: models.runtimeID, models: models.models, selection: selection, unavailableReason: nil)
                            } else {
                                response.models = models
                            }
                        } else if case .snapshot = request.operation {
                            response.snapshot = snapshot
                        } else if case .receipt = request.operation {
                            // The first submission never reached the Host.
                        } else if case let .send(_, messageID, text) = request.operation {
                            sendRequests.withValue { $0 += 1 }
                            #expect(retry && messageID == retryID && text == "Keep this draft")
                            response.acceptedMessageID = messageID
                            response.acceptedMessageFailed = false
                            response.snapshot = snapshot
                        } else {
                            throw AgentWorkflowError("Unexpected chat request")
                        }
                        return response
                    }
                    hosting = NSHostingView(rootView: AnyView(RemoteOrbieConversation(host: host, target: .init(pairID: host.id), manager: manager, endpoint: endpoint).environment(coordinator)))
                } else {
                    coordinator.orbiePanel.selectedAgentID = isOrbiter ? id : nil
                    hosting = NSHostingView(rootView: AnyView(MacOrbiePanelView().environment(coordinator)))
                }
                let window = mount(hosting)
                defer { window.contentView = nil
                    window.close()
                }
                let editorID = isRemote ? "remote-orbie-draft" : "orbie-panel-draft"
                var composer = try await editor(editorID, in: hosting)
                composer.insertText("Keep this draft", replacementRange: .init(location: 0, length: composer.string.utf16.count))
                try await wait { self.find(retry ? "Retry" : "Send message", in: hosting).map(self.enabled) == true }
                try press(await control("Model and reasoning effort", in: hosting))
                try await Task.sleep(for: .milliseconds(100))
                var modelWindow: NSWindow?
                try await wait {
                    modelWindow = NSApp.windows.first { $0.isVisible && self.find("orbie-model-choice", in: $0) != nil }
                    return modelWindow != nil
                }
                let popover = try #require(modelWindow)
                let choice = try #require(find("orbie-model-choice", in: popover))
                let selection = ModelMenuSelection()
                NotificationCenter.default.addObserver(selection, selector: #selector(ModelMenuSelection.opened(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
                defer { NotificationCenter.default.removeObserver(selection) }
                try press(choice)
                try await wait { selection.selected }
                if popover.isVisible {
                    try press(await control("Model and reasoning effort", in: hosting))
                }
                try await wait { !popover.isVisible }
                var managementWindow: NSWindow?
                defer { managementWindow?.contentView = nil
                    managementWindow?.close()
                }
                if surface == "orbiter-management" {
                    let manager = NSHostingView(rootView: MacOrbitersView(service: service, initialSelection: id).environment(coordinator))
                    managementWindow = mount(manager)
                    let send = try await control("Send", in: manager)
                    #expect(!enabled(send))
                    try press(send)
                }
                if surface == "orbiter-rebuild" {
                    let previous = composer
                    orbie.draft = "Other conversation draft"
                    try press(await control("orbie-sidebar-orbie", in: hosting))
                    try await wait { self.textView(in: hosting)?.string == "Other conversation draft" }
                    try await wait { self.find("Send message", in: hosting).map(self.enabled) == true }
                    try press(await control("orbie-sidebar-\(id)", in: hosting))
                    try await wait { self.textView(in: hosting)?.string == "Keep this draft" }
                    composer = try await editor("orbie-panel-draft", in: hosting)
                    #expect(composer !== previous)
                }
                try await wait { self.find(retry ? "Retry" : "Send message", in: hosting).map(self.enabled) == false }
                try await Task.sleep(for: .milliseconds(80))
                let send = try #require(find("Send message", in: hosting))
                #expect(!enabled(send))
                try press(send)
                if retry {
                    try press(await control("Retry", in: hosting))
                }
                let enter = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
                composer.keyDown(with: enter)
                try await Task.sleep(for: .milliseconds(80))
                #expect(composer.string == "Keep this draft" && f.writes.isEmpty && sendRequests.value == 0)
                hold.setValue(false)
                _ = await read.result
                try await Task.sleep(for: .milliseconds(100))
                for sheet in window.sheets {
                    if let ok = find("OK", in: sheet) {
                        try press(ok)
                    }
                }
                try await wait { self.find(retry ? "Retry" : "Send message", in: hosting).map(self.enabled) == true }
                #expect(composer.string == "Keep this draft")
                if let managementWindow {
                    try await wait { self.find("Send", in: managementWindow).map(self.enabled) == true }
                    try press(await control("Send", in: managementWindow))
                    try await wait { !service.isBusy && f.writes.count == 1 && service.drafts[id]?.isEmpty == true }
                    #expect(service.messages.last?.text == "Keep this draft")
                }
                if retry {
                    try press(await control("Retry", in: hosting))
                    try await wait { sendRequests.value == 1 }
                    try await wait { OrbieChatDrafts().draft(host: self.remoteHost.id, conversation: "orbie").attempt == nil }
                }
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
                    return try await coordinator.handleOrbieChat(.init(.models(conversationID: "orbie", refresh: false, selection: kind == "write" ? .init(model: "test-model", effort: "high") : nil, expectedSelection: snapshot.selection, runtimeID: instance.processRuntimeID), expectedHostID: instance.hostID, expectedInstance: instance))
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

    private func browseManagementHistory(_ window: NSWindow, title: String) async throws {
        let content = try #require(window.contentView)
        try await waitForReply("\(title) Reply 105", in: content)
        try press(await control("Earlier Messages", in: window))
        try await waitForReply("\(title) Reply 5", in: content)
        try press(await control("Newer Messages", in: window))
        try await waitForReply("\(title) Reply 105", in: content)
        try press(await control("Earlier Messages", in: window))
        try await waitForReply("\(title) Reply 5", in: content)
        try press(await control("Latest Messages", in: window))
        try await waitForReply("\(title) Reply 105", in: content)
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

    private func withFixture(_ body: @MainActor (AppCoordinator, AgentInteractionTestSupport, OrbieService) async throws -> Void) async throws {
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
            let coordinator = AppCoordinator()
            coordinator.orbie = orbie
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

    private func mount(_ view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        window.orderBack(nil)
        return window
    }

    private func editor(_ id: String, in view: NSObject) async throws -> OrbiePanelComposer.TextView {
        try #require(try await control(id, in: view) as? OrbiePanelComposer.TextView)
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

    private func textView(in view: NSView) -> OrbiePanelComposer.TextView? {
        if let view = view as? OrbiePanelComposer.TextView {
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

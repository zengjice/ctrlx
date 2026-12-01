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

    @Test(arguments: ["selected-management", "new-management", "alias-management", "panel-main", "panel-other", "panel-alias", "panel-management-other"])
    func otherPresentationsPreserveTheChatHistory(surface: String) async throws {
        try await withFixture { coordinator, f, orbie in
            var service = await f.orbiters()
            service.draft = .init(title: "Expert", goal: "Investigate", directory: f.root.path)
            let id = try await service.create(pluginID: "codex", providerID: nil)
            var otherID: String?
            if surface == "panel-other" || surface == "panel-management-other" {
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
            coordinator.orbiePanel.requestFullConversation(id)
            let main = NSHostingView(rootView: MacOrbieView().environment(coordinator))
            let window = mount(main)
            defer { window.contentView = nil
                window.close()
            }
            _ = try await editor("orbiter-draft", in: main)
            let ids = try #require(service.agents.first?.messageIDs)
            await service.loadHistory(endingAt: ids[102])
            let page = service.historyPage, writes = f.writes
            try #require(page.olderPageEndID != nil && page.newerPageEndID != nil)
            if surface == "selected-management" {
                try press(await control("Manage Orbiters…", in: main))
                try await wait { !window.sheets.isEmpty }
                let sheet = try #require(window.sheets.first)
                try await browseManagementHistory(sheet, title: "Expert")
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
                let creation = try #require(service.agents.first?.creation)
                coordinator.orbiePanel.selectedAgentID = surface == "panel-alias" ? "creation/\(creation.id.uuidString)" : id
                let panel = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator))
                let panelWindow = mount(panel)
                try await Task.sleep(for: .milliseconds(200))
                panelWindow.orderBack(nil)
                defer { coordinator.orbiePanel.dismiss(restoreFocus: false)
                    panelWindow.contentView = nil
                    panelWindow.close()
                }
                try await wait { coordinator.orbiePanel.selectedAgentID == id }
                if surface != "panel-alias" {
                    try press(await control("orbie-panel-switcher", in: panel))
                    let target = surface == "panel-main" ? "orbie" : try #require(otherID)
                    var choice: NSObject?
                    try await wait {
                        choice = NSApp.windows.filter(\.isVisible).compactMap { self.find("orbie-panel-agent-\(target)", in: $0) }.first
                        return choice != nil
                    }
                    try press(#require(choice))
                    try await wait { coordinator.orbiePanel.selectedAgentID == (target == "orbie" ? nil : target) }
                }
                if surface == "panel-management-other" {
                    try press(await control("orbie-panel-switcher", in: panel))
                    var manage: NSObject?
                    try await wait {
                        manage = NSApp.windows.filter { $0.isVisible && self.find("orbie-panel-search", in: $0) != nil }
                            .compactMap { self.find("Manage Orbiters…", in: $0) }.first
                        return manage != nil
                    }
                    try press(#require(manage))
                    try await wait { !panelWindow.sheets.isEmpty }
                    let sheet = try #require(panelWindow.sheets.first)
                    try await browseManagementHistory(sheet, title: "Other")
                    try press(await control("Close", in: sheet))
                    try await wait { panelWindow.sheets.isEmpty }
                }
                let editor = try await editor("orbiter-draft", in: main)
                #expect(editor.string == "A private draft")
            }
            #expect(service.historyAgentID == id && service.historyPage.messages == page.messages && service.historyPage.olderPageEndID == page.olderPageEndID && service.historyPage.newerPageEndID == page.newerPageEndID)
            try await waitForReply("Expert Reply 102", in: main)
            #expect(self.find("orbiter-draft", in: main) != nil && f.writes == writes)
            #expect(service.drafts[id] == "A private draft" && orbie.draft.isEmpty)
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
            let hosting = NSHostingView(rootView: MacOrbiterChatView(service: service, record: record, conversations: [], select: { _ in Issue.record("A rejected report must stay in its conversation") }, manage: { }).environment(coordinator))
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
            #expect(orbie.draft == before && f.writes == writes)
            #expect(service.history(record).contains { $0.isPending })
        }
    }

    @Test(arguments: ["orbie", "orbiter", "remote", "orbiter-rebuild", "orbiter-management", "remote-retry"])
    func modelSwitchBlocksBothSendButtonAndReturn(surface: String) async throws {
        let isRemote = surface.hasPrefix("remote"), isOrbiter = surface.hasPrefix("orbiter")
        let retry = surface == "remote-retry"
        let hold = LockIsolated(true), sendRequests = LockIsolated(0)
        defer { hold.setValue(false) }
        try await withFixture { coordinator, f, orbie in
            var instance = try #require(orbie.instance)
            let service = await f.orbiters()
            var id = "orbie"
            if isOrbiter {
                service.draft = .init(title: "Expert", goal: "Investigate", directory: f.root.path)
                id = try await service.create(pluginID: "codex", providerID: nil)
                let record = try #require(service.agents.first)
                instance = try #require(service.currentInstance(record))
                service.historyAgentID = id
                await service.refresh(inspect: false)
            }
            coordinator.orbiters = service
            let models = modelSnapshot(instance)
            let pane = paneState(instance)
            coordinator.windowManager.setPaneStatesForPreview([pane])
            let key = AgentModelDisplayCache.Key(hostID: isRemote ? remoteHost.id : "local", pane: instance.workspacePane, pluginID: instance.pluginID, runtimeID: instance.processRuntimeID, conversationID: instance.conversationID)
            coordinator.agentModelDisplayCache.store(models, for: key)
            let reading = LockIsolated(false)
            let read = Task {
                try await coordinator.agentModelReads.read(paneID: instance.paneID, identity: instance.workspacePane, refresh: false) {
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
                coordinator.orbiePanel.requestFullConversation(isOrbiter ? id : nil)
                hosting = NSHostingView(rootView: AnyView(MacOrbieView().environment(coordinator)))
            }
            let window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            let editorID = isRemote ? "remote-orbie-draft" : isOrbiter ? "orbiter-draft" : "orbie-draft"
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
                _ = try await editor("orbie-draft", in: hosting)
                try await wait { self.find("Send message", in: hosting).map(self.enabled) == true }
                try press(await control("orbie-sidebar-\(id)", in: hosting))
                composer = try await editor("orbiter-draft", in: hosting)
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

    private func waitForReply(_ text: String, in view: NSView) async throws {
        try await wait {
            guard let web = self.webView(in: view) else { return false }
            return (try? await web.callAsyncJavaScript("return document.body.textContent.includes(text)", arguments: ["text": text], in: nil, contentWorld: .page)) as? Bool == true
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

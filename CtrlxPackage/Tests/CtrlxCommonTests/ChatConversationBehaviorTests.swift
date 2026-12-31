#if os(macOS)
    import AppKit
    import WebKit
#endif
import CtrlxNetworking
import Dependencies
import Foundation
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@MainActor
@Suite("Shared conversation behavior across Tab and Role adapters", .serialized)
struct ChatConversationBehaviorTests {
    enum AdapterKind: String, CaseIterable, Sendable {
        case agentTab
        case orbieRole
    }

    @MainActor
    final private class Harness {
        let kind: AdapterKind
        let hostID = UUID()
        let creationID = UUID()
        let paneIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        var generation = UUID()
        var instance: AgentWorkflowInstance
        var pane: PaneState
        var messages: [RichChatMessage] = []
        var textReferences: [AgentChatTextReference] = []
        var historySyncing = false
        var isArchived = false
        var sendHandler: (@MainActor (UUID, String, UUID?) async throws -> (UUID?, Bool, AgentWorkflowInvocationStatus?))?
        var receiptHandler: (@MainActor (UUID) async throws -> (UUID?, Bool, AgentWorkflowInvocationStatus?))?
        var snapshotCalls = 0
        var sendCalls: [(UUID, String)] = []
        var acknowledgements: [MarkHandled] = []
        let negotiation: OrbieChatNegotiation
        let artifactReader: AgentChatArtifactReader

        init(kind: AdapterKind) {
            self.kind = kind
            self.negotiation = OrbieChatNegotiation()
            self.artifactReader = AgentChatArtifactReader()
            let inst = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 101,
                processRuntimeID: "101:boot",
                workspacePane: paneIdentity,
                paneID: "%10",
                conversationID: "conv-1",
                displayName: "Agent",
                workingDirectory: "/repo",
                capabilities: .init(maximumInputBytes: 32_000),
                readiness: .ready
            )
            self.instance = inst
            var p = PaneState(
                paneId: "%10",
                sessionName: "work",
                agentSession: .init(paneId: "%10", pluginID: "codex", state: .doneWorking(summary: "Done"), processRuntimeID: "101:boot", completionTurn: .init(nativeTurnID: "turn-1", transcriptPath: "/tmp/t.jsonl")),
                claudeSessionID: "conv-1",
                workspaceIdentity: paneIdentity
            )
            p.currentPath = "/repo"
            self.pane = p
        }

        func makeAdapter() -> ChatSessionAdapter {
            switch kind {
            case .agentTab:
                let target = AgentChatTarget(workspacePane: paneIdentity, pluginID: "codex", conversationID: "conv-1")
                let endpoint = AgentChatEndpoint(
                    id: "local:\(hostID):%10",
                    title: "Tab Agent",
                    workflowRoute: "local",
                    pane: { [weak self] in self?.pane },
                    acknowledge: { [weak self] handled in self?.acknowledgements.append(handled) },
                    target: target,
                    connected: { true },
                    supported: { true },
                    ready: { true },
                    generation: { [weak self] in self?.generation }
                ) { [weak self] request in
                    guard let self else { throw CancellationError() }
                    var response = AgentChatResponse(hostID: hostID)
                    switch request.operation {
                    case .snapshot:
                        snapshotCalls += 1
                        var snap = AgentChatSnapshot(hostID: hostID, instance: instance)
                        snap.messages = messages
                        snap.textReferences = textReferences
                        snap.historySyncing = historySyncing ? true : nil
                        response.snapshot = snap
                    case let .send(id, text):
                        sendCalls.append((id, text))
                        if let sendHandler {
                            let (accepted, failed, status) = try await sendHandler(id, text, request.expectedParentMessageID)
                            response.acceptedMessageID = accepted
                            response.acceptedMessageFailed = failed
                            response.acceptedMessageStatus = status
                        }
                    case let .receipt(id):
                        if let receiptHandler {
                            let (accepted, failed, status) = try await receiptHandler(id)
                            response.acceptedMessageID = accepted
                            response.acceptedMessageFailed = failed
                            response.acceptedMessageStatus = status
                        }
                    case .models:
                        response.models = .init(runtimeID: instance.processRuntimeID, models: [.init(id: "m1", name: "Model 1", efforts: ["low", "high"], defaultEffort: "low")], selection: .init(model: "m1", effort: "low"), unavailableReason: nil)
                    default:
                        break
                    }
                    return response
                }
                return .agentChat(endpoint: endpoint, artifactReader: artifactReader, fileSource: nil, openTerminal: { })

            case .orbieRole:
                let endpoint = OrbieChatEndpoint(
                    id: "pair-1",
                    name: "Host",
                    isLocal: false,
                    connected: { true },
                    supported: { true },
                    ready: { true },
                    generation: { [weak self] in self?.generation }
                ) { [weak self] request in
                    guard let self else { throw CancellationError() }
                    var response = OrbieChatResponse(hostID: hostID)
                    @MainActor
                    func makeSnapshot() -> OrbieChatSnapshot {
                        var snap = OrbieChatSnapshot(hostID: hostID)
                        snap.conversationID = OrbieChatWire.mainConversation
                        snap.title = "Orbie"
                        snap.enabled = true
                        snap.hasCreation = true
                        snap.creationID = creationID
                        snap.sharedChatVersion = AgentChatWire.version
                        snap.capabilities = [.readOnlyHistory, .writeControls, .roleFollowUp]
                        if isArchived {
                            snap.instance = nil
                            snap.historySource = .saved
                            snap.messages = messages
                            snap.textReferences = textReferences
                        } else {
                            snap.instance = instance
                            snap.historySource = .native
                            var inner = AgentChatSnapshot(hostID: hostID, instance: instance)
                            inner.messages = messages
                            inner.textReferences = textReferences
                            inner.historySyncing = historySyncing ? true : nil
                            snap.chat = inner
                        }
                        return snap
                    }
                    switch request.operation {
                    case .snapshot,
                         .chat(_, .snapshot):
                        snapshotCalls += 1
                        response.snapshot = makeSnapshot()
                    case let .chat(_, .send(id, text)):
                        sendCalls.append((id, text))
                        if let sendHandler {
                            let (accepted, failed, status) = try await sendHandler(id, text, request.expectedParentMessageID)
                            response.acceptedMessageID = accepted
                            response.acceptedMessageFailed = failed
                            response.acceptedMessageStatus = status
                        }
                    case let .chat(_, .receipt(id)):
                        if let receiptHandler {
                            let (accepted, failed, status) = try await receiptHandler(id)
                            response.acceptedMessageID = accepted
                            response.acceptedMessageFailed = failed
                            response.acceptedMessageStatus = status
                        }
                    case .chat(_, .models):
                        response.models = .init(runtimeID: instance.processRuntimeID, models: [.init(id: "m1", name: "Model 1", efforts: ["low", "high"], defaultEffort: "low")], selection: .init(model: "m1", effort: "low"), unavailableReason: nil)
                    default:
                        break
                    }
                    return response
                }
                return .orbieChat(
                    endpoint: endpoint,
                    conversationID: OrbieChatWire.mainConversation,
                    expectedHostID: hostID,
                    title: "Orbie",
                    modelSwitchHostID: "pair-1",
                    negotiation: negotiation,
                    paneForInstance: { [weak self] _ in self?.pane },
                    acknowledge: { [weak self] handled in self?.acknowledgements.append(handled) },
                    loadArtifact: { _, _, _, _ in throw AgentWorkflowError("Unused") }
                )
            }
        }

        var draftNamespace: String {
            kind == .agentTab ? "agent.chat.draft." : "orbie.chat.draft."
        }
    }

    @Test(arguments: AdapterKind.allCases)
    func sendDuplicateReceiptAndCancelPreserveDraft(kind: AdapterKind) async throws {
        let harness = Harness(kind: kind)
        let adapter = harness.makeAdapter()
        let pagination = ChatPaginationState()
        _ = try await adapter.loadSnapshot(pagination, nil, harness.hostID, nil, false, false)

        let preferences = PreferencesService.inMemory()
        let drafts = ChatDrafts(preferences: preferences, namespace: harness.draftNamespace)
        drafts.setText("Important prompt", host: adapter.draftScopeHost, conversation: adapter.initialDraftScope)
        let attempt = try drafts.beginSend(
            host: adapter.draftScopeHost,
            conversation: adapter.initialDraftScope,
            hostID: harness.hostID,
            instance: harness.instance,
            creationID: kind == .orbieRole ? harness.creationID : nil,
            clearComposer: true
        )

        var seenIDs: Set<UUID> = []
        harness.sendHandler = { id, _, _ in
            let inserted = seenIDs.insert(id).inserted
            if !inserted {
                return (id, false, .running)
            }
            return (nil, false, nil)
        }
        let first = try await adapter.send(attempt)
        #expect(first.acceptedMessageID == nil)
        drafts.restoreUnconfirmedInput(attempt.id, host: adapter.draftScopeHost, conversation: adapter.initialDraftScope)
        #expect(drafts.draft(host: adapter.draftScopeHost, conversation: adapter.initialDraftScope).text == "Important prompt")

        // Cancelled receipt counts as failed and keeps the restored draft.
        harness.receiptHandler = { id in (id, true, .cancelled) }
        let receipt = try await adapter.receipt(attempt)
        #expect(receipt.acceptedMessageID == attempt.id)
        #expect(receipt.acceptedMessageFailed)
        #expect(receipt.acceptedMessageStatus == .cancelled)
        drafts.acknowledge(attempt.id, failed: true, host: adapter.draftScopeHost, conversation: adapter.initialDraftScope)
        let after = drafts.draft(host: adapter.draftScopeHost, conversation: adapter.initialDraftScope)
        #expect(after.attempt == nil && after.text == "Important prompt")
    }

    @Test(arguments: AdapterKind.allCases)
    func lateReceiptDoesNotClearRetypedOrAttachmentOnlyEdits(kind: AdapterKind) throws {
        let harness = Harness(kind: kind)
        let adapter = harness.makeAdapter()
        let preferences = PreferencesService.inMemory()
        let drafts = ChatDrafts(preferences: preferences, namespace: harness.draftNamespace)
        let host = adapter.draftScopeHost
        let scope = adapter.initialDraftScope

        drafts.setText("Same text", host: host, conversation: scope)
        let attempt = try drafts.beginSend(host: host, conversation: scope, hostID: harness.hostID, instance: harness.instance, clearComposer: true)
        drafts.restoreUnconfirmedInput(attempt.id, host: host, conversation: scope)
        drafts.setText("", host: host, conversation: scope)
        drafts.setText("Same text", host: host, conversation: scope)

        // Simulate reopen before late success receipt arrives.
        let reopened = ChatDrafts(preferences: preferences, namespace: harness.draftNamespace)
        reopened.acknowledge(attempt.id, failed: false, host: host, conversation: scope)
        #expect(reopened.draft(host: host, conversation: scope).text == "Same text")
        #expect(reopened.draft(host: host, conversation: scope).attempt == nil)

        // Attachment-only edit after restore also survives late success.
        let second = try reopened.beginSend(host: host, conversation: scope, hostID: harness.hostID, instance: harness.instance, clearComposer: true)
        reopened.restoreUnconfirmedInput(second.id, host: host, conversation: scope)
        reopened.setAttachments([.init(name: "diagram.png", path: "/tmp/diagram.png")], host: host, conversation: scope)
        try reopened.migrate(host: host, from: scope, to: scope + ":migrated")
        reopened.acknowledge(second.id, failed: false, host: host, conversation: scope + ":migrated")
        let migrated = reopened.draft(host: host, conversation: scope + ":migrated")
        #expect(migrated.text == "Same text")
        #expect(migrated.attachments.count == 1)
    }

    @Test(arguments: AdapterKind.allCases)
    func paginationAndCacheIsolateGenerationSourceAndCursor(kind: AdapterKind) {
        let harness = Harness(kind: kind)
        var pagination = ChatPaginationState()
        let initial = pagination
        let older = UUID()
        pagination.loadEarlier(cursor: older)
        #expect(!pagination.isCurrent(initial))
        #expect(pagination.cursor == older && pagination.isViewingEarlier && pagination.canGoNewer)

        let olderRequest = pagination
        pagination.invalidateRequests()
        #expect(!pagination.isCurrent(olderRequest))
        #expect(pagination.cursor == older)

        let movedNewer = pagination.loadNewer(savedNewerCursor: nil, isLegacyV1: false)
        #expect(movedNewer)
        #expect(pagination.cursor == nil && !pagination.isViewingEarlier)

        pagination.loadEarlier(cursor: older)
        pagination.switchSource(.saved)
        #expect(pagination.source == .saved && pagination.cursor == nil && !pagination.canGoNewer)
        #expect(pagination.allowsPagination(from: .saved) && !pagination.allowsPagination(from: .native))
        pagination.switchSource(.native)
        #expect(pagination.allowsPagination(from: .native) && !pagination.allowsPagination(from: .saved))
        pagination.resetSourceAndPagination()
        #expect(pagination.allowsPagination(from: .native) && pagination.allowsPagination(from: .saved))

        #expect(!pagination.canPaginate(snapshotSource: .native, conversationID: "orbie"))
        let loadedVersion = pagination.requestVersion
        pagination.markLoaded(requestVersion: loadedVersion, source: .native, conversationID: "orbie")
        let snapshotAfterMark = pagination
        pagination.markLoaded(requestVersion: loadedVersion, source: .native, conversationID: "orbie")
        #expect(pagination == snapshotAfterMark && pagination.requestVersion == loadedVersion)
        #expect(pagination.canPaginate(snapshotSource: .native, conversationID: "orbie"))
        #expect(!pagination.canPaginate(snapshotSource: .saved, conversationID: "orbie"))
        #expect(!pagination.canPaginate(snapshotSource: .native, conversationID: "other"))
        pagination.loadEarlier(cursor: older)
        #expect(!pagination.canPaginate(snapshotSource: .native, conversationID: "orbie"))
        pagination.markLoaded(requestVersion: pagination.requestVersion, source: .native, conversationID: "orbie")
        #expect(pagination.canPaginate(snapshotSource: .native, conversationID: "orbie"))
        pagination.clearLoaded()
        #expect(!pagination.canPaginate(snapshotSource: .native, conversationID: "orbie"))

        let cache = ChatPageCache()
        let genA = UUID(), genB = UUID()
        let keyA = ChatPageCache.Key(route: "r", generation: genA, hostID: harness.hostID, conversationID: "c", creationID: nil, source: .native, cursor: nil, liveBinding: .init(harness.instance))
        let keyB = ChatPageCache.Key(route: "r", generation: genB, hostID: harness.hostID, conversationID: "c", creationID: nil, source: .native, cursor: nil, liveBinding: .init(harness.instance))
        let keySaved = ChatPageCache.Key(route: "r", generation: genA, hostID: harness.hostID, conversationID: "c", creationID: nil, source: .saved, cursor: nil, liveBinding: .init(harness.instance))
        let cached = ChatPageCache.CachedPage(messages: [.init(id: UUID(), text: "Hi", answer: "Hello")], textReferences: [], olderCursor: nil, newerCursor: nil, historyRevision: nil, historyGeneration: nil, historyPageID: nil)
        cache.save(cached, for: keyA)
        #expect(cache.page(for: keyA)?.messages.count == 1)
        #expect(cache.page(for: keyB) == nil)
        #expect(cache.page(for: keySaved) == nil)
    }

    @Test(arguments: AdapterKind.allCases)
    func modelSwitchMutexNormalizesEmptyConversationIDAndIsolatesTargets(kind: AdapterKind) {
        let harness = Harness(kind: kind)
        let adapter = harness.makeAdapter()
        let switches = AgentModelSwitches()
        var emptyConv = harness.instance
        emptyConv.conversationID = ""
        let fromInstance = AgentModelSwitches.Target(hostID: adapter.modelSwitchHostID, instance: emptyConv)
        let fromNil = AgentModelSwitches.Target(hostID: adapter.modelSwitchHostID ?? "local", serverID: emptyConv.workspacePane.serverID, paneID: emptyConv.workspacePane.paneID, pluginID: emptyConv.pluginID, runtimeID: emptyConv.processRuntimeID, conversationID: nil)
        #expect(fromInstance == fromNil)
        #expect(switches.begin(fromInstance))
        #expect(!switches.begin(fromNil))
        #expect(switches.isSwitching(hostID: adapter.modelSwitchHostID, instance: emptyConv))

        var other = harness.instance
        other.conversationID = "conv-2"
        #expect(!switches.isSwitching(hostID: adapter.modelSwitchHostID, instance: other))
        switches.end(fromNil)
        #expect(!switches.isSwitching(hostID: adapter.modelSwitchHostID, instance: emptyConv))
    }

    #if os(macOS)
        @Test(arguments: AdapterKind.allCases)
        func mountedConversationGuardsUnreadAndModelSwitch(kind: AdapterKind) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let harness = Harness(kind: kind)
            let messageID = UUID()
            let fullRef = AgentChatTextReference(messageID: messageID, part: .answer, byteCount: AgentChatTextReader.maximumRenderedAnswerBytes + 1, sha256: String(repeating: "0", count: 64))
            harness.messages = [
                RichChatMessage(id: messageID, text: "Hello", answer: "Truncated preview", source: .init(harness.instance), completionTurn: .init(nativeTurnID: "turn-1", transcriptPath: "/tmp/t.jsonl")),
            ]
            harness.textReferences = [fullRef]

            let preferences = PreferencesService.inMemory()
            let drafts = ChatDrafts(preferences: preferences, namespace: harness.draftNamespace)
            let switches = AgentModelSwitches()
            let target = AgentModelSwitches.Target(hostID: kind == .agentTab ? "local" : "pair-1", instance: harness.instance)
            #expect(switches.begin(target))

            let adapter = harness.makeAdapter()
            drafts.setText("Draft text", host: adapter.draftScopeHost, conversation: adapter.initialDraftScope)
            let view = ChatConversationView(adapter: adapter, drafts: drafts, isVisible: true)
                .environment(\.scenePhase, .active)
                .environment(\.agentModelSwitches, switches)
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: view)
            window.contentView = hosting
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline, harness.snapshotCalls == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(150))
            // Reply exceeding 512 KiB must not clear unread.
            #expect(harness.acknowledgements.isEmpty)

            // Send button stays disabled while model switch is active for this target.
            let sendID = adapter.sendAccessibilityID
            func find(_ id: String, in node: NSObject) -> NSObject? {
                let sel = NSSelectorFromString("accessibilityIdentifier")
                if node.responds(to: sel), node.perform(sel)?.takeUnretainedValue() as? String == id {
                    return node
                }
                let kids = NSSelectorFromString("accessibilityChildren")
                if node.responds(to: kids) {
                    for child in node.perform(kids)?.takeUnretainedValue() as? [NSObject] ?? [] {
                        if let hit = find(id, in: child) {
                            return hit
                        }
                    }
                }
                return nil
            }
            func isEnabled(_ node: NSObject) -> Bool {
                let sel = NSSelectorFromString("isAccessibilityEnabled")
                guard let imp = node.method(for: sel) else { return false }
                return unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, sel)
            }
            let sendButton = try #require(find(sendID, in: hosting))
            #expect(!isEnabled(sendButton))

            switches.end(target)
            let enableDeadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < enableDeadline, !isEnabled(sendButton) {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(isEnabled(sendButton))
        }

        @Test
        func savedPageStopWaitingUsesNegotiatedControlsSnapshotForPendingFollowUp() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let harness = Harness(kind: .orbieRole)
            let mainID = UUID(), followUpID = UUID()
            let mainPending = AgentChatPendingMessage(id: mainID, instance: harness.instance)
            let followUpPending = AgentChatPendingMessage(id: followUpID, instance: harness.instance)
            let negotiation = OrbieChatNegotiation()
            var observedOps: [ManageOrbieChat.Operation] = []

            let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { harness.generation }) { request in
                observedOps.append(request.operation)
                var response = OrbieChatResponse(hostID: harness.hostID)
                switch request.operation {
                case .snapshot:
                    var snap = OrbieChatSnapshot(hostID: harness.hostID)
                    snap.sharedChatVersion = AgentChatWire.version
                    snap.capabilities = [.readOnlyHistory, .writeControls, .roleFollowUp]
                    snap.creationID = harness.creationID
                    snap.instance = harness.instance
                    snap.enabled = true
                    snap.hasCreation = true
                    snap.historySource = .saved
                    snap.messages = [.init(id: mainID, text: "Main", answer: nil, pending: true, source: .init(harness.instance))]
                    snap.pendingMessage = mainPending
                    response.snapshot = snap
                case .chat(_, .snapshot):
                    var snap = OrbieChatSnapshot(hostID: harness.hostID)
                    snap.sharedChatVersion = AgentChatWire.version
                    snap.capabilities = [.readOnlyHistory, .writeControls, .roleFollowUp]
                    snap.creationID = harness.creationID
                    snap.instance = harness.instance
                    snap.enabled = true
                    snap.hasCreation = true
                    snap.historySource = .saved
                    var chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
                    chat.pendingMessage = followUpPending
                    chat.inputIssue = "Follow-up unconfirmed"
                    snap.chat = chat
                    response.snapshot = snap
                case let .chat(_, .stopWaiting(pending)):
                    response.acceptedMessageID = pending.id
                    response.acceptedMessageFailed = true
                    response.acceptedMessageStatus = .cancelled
                case .stop:
                    throw AgentWorkflowError("Must not downgrade follow-up stopWaiting to legacy .stop")
                default:
                    break
                }
                return response
            }
            let adapter = ChatSessionAdapter.orbieChat(
                endpoint: endpoint,
                conversationID: "orbie",
                expectedHostID: harness.hostID,
                title: "Orbie",
                modelSwitchHostID: "pair-1",
                negotiation: negotiation,
                loadArtifact: { _, _, _, _ in throw CancellationError() }
            )
            let drafts = ChatDrafts(preferences: .inMemory(), namespace: "test.stop.")
            var pagination = ChatPaginationState()
            pagination.switchSource(.saved)
            let view = ChatConversationView(adapter: adapter, drafts: drafts, pagination: .constant(pagination), isVisible: true)
                .environment(\.scenePhase, .active)
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: view)
            window.contentView = hosting
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            func find(_ id: String, in node: NSObject) -> NSObject? {
                for attr in ["accessibilityIdentifier", "accessibilityLabel", "accessibilityValue"] {
                    let sel = NSSelectorFromString(attr)
                    if node.responds(to: sel), node.perform(sel)?.takeUnretainedValue() as? String == id {
                        return node
                    }
                }
                let kids = NSSelectorFromString("accessibilityChildren")
                if node.responds(to: kids) {
                    for child in node.perform(kids)?.takeUnretainedValue() as? [NSObject] ?? [] {
                        if let hit = find(id, in: child) {
                            return hit
                        }
                    }
                }
                return nil
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while
                ContinuousClock.now < deadline,
                !(find("Follow-up unconfirmed", in: hosting) != nil && find("agent-chat-stop-waiting", in: hosting) != nil) {
                try await Task.sleep(for: .milliseconds(25))
            }
            let stopButton = try #require(find("agent-chat-stop-waiting", in: hosting))
            let pressSel = NSSelectorFromString("accessibilityPerformPress")
            let imp = try #require(stopButton.method(for: pressSel))
            _ = unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(stopButton, pressSel)

            let sheetDeadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < sheetDeadline, window.sheets.isEmpty {
                try await Task.sleep(for: .milliseconds(25))
            }
            let sheet = try #require(window.sheets.first)
            let confirm = try #require(find("Stop Waiting", in: sheet))
            let confirmImp = try #require(confirm.method(for: pressSel))
            _ = unsafeBitCast(confirmImp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(confirm, pressSel)
            let opDeadline = ContinuousClock.now + .seconds(3)
            while
                ContinuousClock.now < opDeadline,
                !(window.sheets.isEmpty && observedOps.contains(where: {
                    if case .chat(_, .stopWaiting) = $0 {
                        true
                    } else {
                        false
                    }
                })) {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(observedOps.contains(where: {
                if case let .chat(_, .stopWaiting(p)) = $0 {
                    p.id == followUpID
                } else {
                    false
                }
            }))
            // Also verify directly through the controls snapshot that adapter routes follow-up B to negotiated stopWaiting.
            var controlsSnap = OrbieChatSnapshot(hostID: harness.hostID)
            controlsSnap.sharedChatVersion = AgentChatWire.version
            controlsSnap.capabilities = [.readOnlyHistory, .writeControls, .roleFollowUp]
            controlsSnap.creationID = harness.creationID
            controlsSnap.instance = harness.instance
            controlsSnap.historySource = .saved
            var chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
            chat.pendingMessage = followUpPending
            controlsSnap.chat = chat
            let controlsPage = ChatPageSnapshot.from(orbie: controlsSnap, requested: "orbie")
            let receipt = try await adapter.stopWaiting(followUpPending, controlsPage)
            #expect(receipt.acceptedMessageID == followUpID && receipt.acceptedMessageStatus == .cancelled)
            #expect(!observedOps.contains(where: {
                if case .stop = $0 {
                    true
                } else {
                    false
                }
            }))
        }

        private static func findAccessibility(_ target: String, in node: NSObject) -> NSObject? {
            for attr in ["accessibilityIdentifier", "accessibilityLabel", "accessibilityValue"] {
                let sel = NSSelectorFromString(attr)
                if node.responds(to: sel), node.perform(sel)?.takeUnretainedValue() as? String == target {
                    return node
                }
            }
            let kids = NSSelectorFromString("accessibilityChildren")
            if node.responds(to: kids) {
                for child in node.perform(kids)?.takeUnretainedValue() as? [NSObject] ?? [] {
                    if let hit = findAccessibility(target, in: child) {
                        return hit
                    }
                }
            }
            return nil
        }

        private static func pressAccessibility(_ node: NSObject) throws {
            let sel = NSSelectorFromString("accessibilityPerformPress")
            let imp = try #require(node.method(for: sel))
            _ = unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, sel)
        }

        private static func isAccessibilityEnabled(_ node: NSObject) -> Bool {
            let sel = NSSelectorFromString("isAccessibilityEnabled")
            guard let imp = node.method(for: sel) else { return false }
            return unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, sel)
        }

        @MainActor @Observable
        final class MountedPaginationBox {
            var pagination = ChatPaginationState()
            var generation = UUID()
            var refreshRevision = 0
        }

        struct MountedPaginationHost: View {
            @Bindable var box: MountedPaginationBox
            let makeAdapter: @MainActor () -> ChatSessionAdapter
            let drafts: ChatDrafts

            var body: some View {
                ChatConversationView(
                    adapter: makeAdapter(),
                    drafts: drafts,
                    pagination: $box.pagination,
                    isVisible: true,
                    refreshRevision: box.refreshRevision
                )
                .environment(\.scenePhase, .active)
            }
        }

        @Test
        func observeReceiptWaitsUntilInitialSnapshotNegotiatesOnReconnect() async throws {
            _ = NSApplication.shared
            let harness = Harness(kind: .orbieRole)
            let negotiation = OrbieChatNegotiation()
            let drafts = ChatDrafts(preferences: .inMemory(), namespace: "test.receipt.wait.")
            drafts.setText("Keep me safe", host: "pair-1", conversation: "orbie")
            let attempt = try drafts.beginSend(host: "pair-1", conversation: "orbie", hostID: harness.hostID, instance: harness.instance, creationID: harness.creationID, clearComposer: true)
            drafts.restoreUnconfirmedInput(attempt.id, host: "pair-1", conversation: "orbie")

            var snapshotContinuation: CheckedContinuation<Void, Never>?
            var snapshotStarted = false
            var legacyReceiptCalls = 0
            var negotiatedReceiptCalls = 0

            let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { harness.generation }) { request in
                var response = OrbieChatResponse(hostID: harness.hostID)
                switch request.operation {
                case .snapshot:
                    if !snapshotStarted {
                        snapshotStarted = true
                        await withCheckedContinuation { snapshotContinuation = $0 }
                    }
                    var snap = OrbieChatSnapshot(hostID: harness.hostID)
                    snap.sharedChatVersion = AgentChatWire.version
                    snap.capabilities = [.readOnlyHistory, .writeControls, .roleFollowUp]
                    snap.creationID = harness.creationID
                    snap.instance = harness.instance
                    snap.enabled = true
                    snap.hasCreation = true
                    snap.historySource = .saved
                    response.snapshot = snap
                case .receipt:
                    legacyReceiptCalls += 1
                    // Legacy v1 would erroneously mark an uncertain message accepted.
                    response.acceptedMessageID = attempt.id
                    response.acceptedMessageFailed = false
                case .chat(_, .receipt):
                    negotiatedReceiptCalls += 1
                default:
                    break
                }
                return response
            }
            let adapter = ChatSessionAdapter.orbieChat(
                endpoint: endpoint,
                conversationID: "orbie",
                expectedHostID: harness.hostID,
                title: "Orbie",
                modelSwitchHostID: "pair-1",
                negotiation: negotiation,
                pageCache: ChatPageCache(),
                loadArtifact: { _, _, _, _ in throw CancellationError() }
            )
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ChatConversationView(adapter: adapter, drafts: drafts, isVisible: true).environment(\.scenePhase, .active))
            window.orderBack(nil)
            defer {
                snapshotContinuation?.resume()
                snapshotContinuation = nil
                window.contentView = nil
                window.close()
            }

            let startDeadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < startDeadline, !snapshotStarted {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(snapshotStarted)
            // Exceed observeReceipt's 2s timer while the initial snapshot is still in flight.
            try await Task.sleep(for: .milliseconds(2_300))
            #expect(legacyReceiptCalls == 0 && negotiatedReceiptCalls == 0)
            #expect(drafts.draft(host: "pair-1", conversation: "orbie").attempt?.id == attempt.id)
            #expect(drafts.draft(host: "pair-1", conversation: "orbie").text == "Keep me safe")

            // Complete negotiation and confirm receipt switches to negotiated .chat(.receipt).
            snapshotContinuation?.resume()
            snapshotContinuation = nil
            let receiptDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < receiptDeadline, negotiatedReceiptCalls == 0 {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(negotiatedReceiptCalls >= 1 && legacyReceiptCalls == 0)
            #expect(drafts.draft(host: "pair-1", conversation: "orbie").attempt?.id == attempt.id)
            #expect(drafts.draft(host: "pair-1", conversation: "orbie").text == "Keep me safe")
        }

        @Test
        func savedPageAvoidsRefreshStormPreservesControlsAndFreezesStopWaiting() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let harness = Harness(kind: .orbieRole)
            let mainID = UUID(), followUpID = UUID()
            let mainPending = AgentChatPendingMessage(id: mainID, instance: harness.instance)
            let followUpPending = AgentChatPendingMessage(id: followUpID, instance: harness.instance)
            let rev1 = UUID(), rev2 = UUID()
            var fullRevision: UUID? = rev1
            var controlsRevision: UUID? = rev1
            var fullSnapshotCalls = 0
            var controlsCalls = 0
            var failControls = false
            var failedControlsCalls = 0
            var observedOps: [ManageOrbieChat.Operation] = []

            let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { harness.generation }) { request in
                observedOps.append(request.operation)
                var response = OrbieChatResponse(hostID: harness.hostID)
                switch request.operation {
                case .snapshot:
                    fullSnapshotCalls += 1
                    var snap = OrbieChatSnapshot(hostID: harness.hostID)
                    snap.sharedChatVersion = AgentChatWire.version
                    snap.capabilities = [.readOnlyHistory, .writeControls, .roleFollowUp]
                    snap.creationID = harness.creationID
                    snap.instance = harness.instance
                    snap.enabled = true
                    snap.hasCreation = true
                    snap.historySource = .saved
                    snap.historyRevision = fullRevision
                    snap.messages = [.init(id: mainID, text: "Main", answer: nil, pending: true, source: .init(harness.instance))]
                    snap.pendingMessage = mainPending
                    response.snapshot = snap
                case .chat(_, .snapshot):
                    if failControls {
                        failedControlsCalls += 1
                        throw AgentWorkflowError("transient")
                    }
                    controlsCalls += 1
                    var snap = OrbieChatSnapshot(hostID: harness.hostID)
                    snap.sharedChatVersion = AgentChatWire.version
                    snap.capabilities = [.readOnlyHistory, .writeControls, .roleFollowUp]
                    snap.creationID = harness.creationID
                    snap.instance = harness.instance
                    snap.enabled = true
                    snap.hasCreation = true
                    snap.historySource = .saved
                    var chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
                    chat.historyRevision = controlsRevision
                    chat.pendingMessage = followUpPending
                    chat.inputIssue = "Follow-up unconfirmed"
                    snap.chat = chat
                    response.snapshot = snap
                case let .chat(_, .stopWaiting(pending)):
                    response.acceptedMessageID = pending.id
                    response.acceptedMessageFailed = true
                    response.acceptedMessageStatus = .cancelled
                case .stop:
                    throw AgentWorkflowError("Must not downgrade stopWaiting to legacy .stop")
                default:
                    break
                }
                return response
            }
            let adapter = ChatSessionAdapter.orbieChat(
                endpoint: endpoint,
                conversationID: "orbie",
                expectedHostID: harness.hostID,
                title: "Orbie",
                modelSwitchHostID: "pair-1",
                negotiation: OrbieChatNegotiation(),
                pageCache: ChatPageCache(),
                loadArtifact: { _, _, _, _ in throw CancellationError() }
            )
            var pagination = ChatPaginationState()
            pagination.switchSource(.saved)
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: ChatConversationView(adapter: adapter, drafts: ChatDrafts(preferences: .inMemory(), namespace: "test.saved.storm."), pagination: .constant(pagination), isVisible: true).environment(\.scenePhase, .active))
            window.contentView = hosting
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            // #12: Wait for the first controls poll (~1.2s) and verify it does NOT trigger an immediate full-page refresh.
            let firstPollDeadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < firstPollDeadline, controlsCalls < 1 {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(controlsCalls == 1)
            try await Task.sleep(for: .milliseconds(200))
            #expect(fullSnapshotCalls == 1)
            #expect(Self.findAccessibility("Follow-up unconfirmed", in: hosting) != nil)

            // Wait through the second controls poll (~2.2s); at most the single 2s periodic refresh may run, never a storm.
            let pollDeadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < pollDeadline, controlsCalls < 2 {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(150))
            let baselineSnapshots = fullSnapshotCalls
            #expect(controlsCalls >= 2 && baselineSnapshots <= 2)
            #expect(Self.findAccessibility("Follow-up unconfirmed", in: hosting) != nil)

            // #12: Advancing controls historyRevision triggers a full-page refresh while preserving live controls.
            // Returning nil on that refreshed full page also exercises the older-v2-Host nil-revision guard on the next controls poll.
            fullRevision = nil
            controlsRevision = rev2
            let refreshDeadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < refreshDeadline, fullSnapshotCalls <= baselineSnapshots {
                try await Task.sleep(for: .milliseconds(25))
            }
            let afterRev2 = fullSnapshotCalls
            #expect(afterRev2 == baselineSnapshots + 1)
            #expect(Self.findAccessibility("Follow-up unconfirmed", in: hosting) != nil)

            let nilControlsBefore = controlsCalls
            let nilPollDeadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < nilPollDeadline, controlsCalls <= nilControlsBefore {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(150))
            #expect(fullSnapshotCalls == afterRev2)

            // #4: Open stop-waiting confirmation for B, clear controls via a transient controls failure, then confirm.
            let stopButton = try #require(Self.findAccessibility("agent-chat-stop-waiting", in: hosting))
            try Self.pressAccessibility(stopButton)
            let sheetDeadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < sheetDeadline, window.sheets.isEmpty {
                try await Task.sleep(for: .milliseconds(25))
            }
            let sheet = try #require(window.sheets.first)

            failControls = true
            let clearDeadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < clearDeadline, failedControlsCalls == 0 {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(100))
            let confirm = try #require(Self.findAccessibility("Stop Waiting", in: sheet))
            try Self.pressAccessibility(confirm)

            let opDeadline = ContinuousClock.now + .seconds(3)
            while
                ContinuousClock.now < opDeadline,
                !observedOps.contains(where: {
                    if case let .chat(_, .stopWaiting(p)) = $0 {
                        p.id == followUpID
                    } else {
                        false
                    }
                }) {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(observedOps.contains(where: {
                if case let .chat(_, .stopWaiting(p)) = $0 {
                    p.id == followUpID
                } else {
                    false
                }
            }))
            #expect(!observedOps.contains(where: {
                if case .stop = $0 {
                    true
                } else {
                    false
                }
            }))
        }

        @Test
        func rolePaginationClearsSourceAndCursorOnDowngradeAndNativeFallback() async throws {
            _ = NSApplication.shared
            let harness = Harness(kind: .orbieRole)
            let box = MountedPaginationBox()
            box.pagination.switchSource(.native)
            let negotiation = OrbieChatNegotiation()
            let m6 = UUID(), m7 = UUID(), m4 = UUID(), nativeCursor = UUID()
            var mode = "v2-native" // "v2-native", "v1", "v2-archived"
            var requestedEndingAts: [UUID?] = []

            let makeAdapter: @MainActor () -> ChatSessionAdapter = {
                let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { box.generation }) { request in
                    var response = OrbieChatResponse(hostID: harness.hostID)
                    var snap = OrbieChatSnapshot(hostID: harness.hostID)
                    snap.creationID = harness.creationID
                    snap.enabled = true
                    snap.hasCreation = true
                    switch mode {
                    case "v2-native":
                        snap.instance = harness.instance
                        snap.sharedChatVersion = AgentChatWire.version
                        snap.capabilities = [.readOnlyHistory, .writeControls]
                        snap.historySource = .native
                        var chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
                        chat.messages = [.init(id: UUID(), text: "Native", answer: "Live", source: .init(harness.instance))]
                        snap.chat = chat
                    case "v1":
                        snap.instance = harness.instance
                        if case let .snapshot(_, endingAt) = request.operation {
                            requestedEndingAts.append(endingAt)
                            if endingAt == m6 {
                                snap.messages = [.init(id: m4, text: "M4", answer: "Earlier", source: .init(harness.instance))]
                            } else {
                                snap.messages = [.init(id: m7, text: "M7", answer: "Latest", source: .init(harness.instance))]
                                snap.olderPageEndID = m6
                            }
                        }
                    case "v2-archived":
                        snap.instance = nil
                        snap.sharedChatVersion = AgentChatWire.version
                        snap.capabilities = [.readOnlyHistory, .writeControls]
                        snap.historySource = .saved
                        if case let .snapshot(_, endingAt) = request.operation {
                            requestedEndingAts.append(endingAt)
                            if endingAt == nativeCursor {
                                throw AgentWorkflowError("This history page is no longer available.")
                            }
                        }
                        snap.messages = [.init(id: m7, text: "M7", answer: "Saved", source: .init(harness.instance))]
                    default:
                        break
                    }
                    response.snapshot = snap
                    return response
                }
                return ChatSessionAdapter.orbieChat(
                    endpoint: endpoint,
                    conversationID: "orbie",
                    expectedHostID: harness.hostID,
                    title: "Orbie",
                    modelSwitchHostID: "pair-1",
                    negotiation: negotiation,
                    pageCache: ChatPageCache(),
                    loadArtifact: { _, _, _, _ in throw CancellationError() }
                )
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 520, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: MountedPaginationHost(box: box, makeAdapter: makeAdapter, drafts: ChatDrafts(preferences: .inMemory(), namespace: "test.page.reset.")))
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            // Wait for initial v2 native load.
            var deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !negotiation.supports(.readOnlyHistory) {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(box.pagination.source == .native)

            // Path 1: Downgrade to v1 while on manual Live Chat (even with cursor == nil) clears source.
            mode = "v1"
            requestedEndingAts.removeAll()
            box.generation = UUID()
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !(negotiation.hasRecorded && !negotiation.supports(.readOnlyHistory) && box.pagination.source == nil) {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(box.pagination.source == nil && box.pagination.cursor == nil)

            // Clicking Earlier on v1 stays on m6 instead of bouncing back to latest.
            requestedEndingAts.removeAll()
            box.pagination.loadEarlier(cursor: m6)
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !requestedEndingAts.contains(m6) {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(150))
            #expect(box.pagination.cursor == m6 && box.pagination.source == nil)

            // Path 2: Return to v2 native earlier page, then Agent exits and falls back to Saved Records.
            mode = "v2-native"
            box.pagination.resetSourceAndPagination()
            box.generation = UUID()
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !negotiation.supports(.readOnlyHistory) {
                try await Task.sleep(for: .milliseconds(25))
            }
            box.pagination.loadEarlier(cursor: nativeCursor)
            try await Task.sleep(for: .milliseconds(150))

            mode = "v2-archived"
            requestedEndingAts.removeAll()
            box.refreshRevision += 1
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, box.pagination.cursor != nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(box.pagination.cursor == nil && box.pagination.source == nil)
            box.refreshRevision += 1
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, requestedEndingAts.isEmpty {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(!requestedEndingAts.contains(nativeCursor))

            // Control: explicit switchSource(.saved) keeps .saved source.
            box.pagination.switchSource(.saved)
            box.refreshRevision += 1
            try await Task.sleep(for: .milliseconds(150))
            #expect(box.pagination.source == .saved)
        }

        @Test
        func paginationDisablesStaleEarlierDuringSourceSwitchInBothDirections() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let harness = Harness(kind: .orbieRole)
            let box = MountedPaginationBox()
            let negotiation = OrbieChatNegotiation()
            let nativeOlder = UUID(), savedOlder = UUID()
            var holdSaved = false
            var savedContinuation: CheckedContinuation<Void, Never>?
            var savedStarted = false
            var holdNative = false
            var nativeContinuation: CheckedContinuation<Void, Never>?
            var nativeStarted = false
            var savedEndingAts: [UUID?] = []
            var nativeEndingBefores: [UUID?] = []

            let makeAdapter: @MainActor () -> ChatSessionAdapter = {
                let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { box.generation }) { request in
                    var response = OrbieChatResponse(hostID: harness.hostID)
                    var snap = OrbieChatSnapshot(hostID: harness.hostID)
                    snap.sharedChatVersion = AgentChatWire.version
                    snap.capabilities = [.readOnlyHistory, .writeControls]
                    snap.creationID = harness.creationID
                    snap.instance = harness.instance
                    snap.enabled = true
                    snap.hasCreation = true
                    switch request.operation {
                    case let .snapshot(_, endingAt) where request.historySource == .saved:
                        savedEndingAts.append(endingAt)
                        if holdSaved, endingAt == nil, !savedStarted {
                            savedStarted = true
                            await withCheckedContinuation { savedContinuation = $0 }
                        }
                        if endingAt == nativeOlder {
                            throw AgentWorkflowError("This history page is no longer available.")
                        }
                        snap.historySource = .saved
                        snap.messages = [.init(id: UUID(), text: "S", answer: "Saved", source: .init(harness.instance))]
                        snap.olderPageEndID = endingAt == nil ? savedOlder : nil
                    case let .chat(_, .snapshot(endingBefore)):
                        nativeEndingBefores.append(endingBefore)
                        if holdNative, endingBefore == nil, !nativeStarted {
                            nativeStarted = true
                            await withCheckedContinuation { nativeContinuation = $0 }
                        }
                        snap.historySource = .native
                        var chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
                        chat.messages = [.init(id: UUID(), text: "N", answer: "Native", source: .init(harness.instance))]
                        chat.olderPageBeforeID = endingBefore == nil ? nativeOlder : nil
                        snap.chat = chat
                    default:
                        snap.historySource = .native
                        var chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
                        chat.messages = [.init(id: UUID(), text: "N", answer: "Native", source: .init(harness.instance))]
                        chat.olderPageBeforeID = nativeOlder
                        snap.chat = chat
                    }
                    response.snapshot = snap
                    return response
                }
                return ChatSessionAdapter.orbieChat(
                    endpoint: endpoint,
                    conversationID: "orbie",
                    expectedHostID: harness.hostID,
                    title: "Orbie",
                    modelSwitchHostID: "pair-1",
                    negotiation: negotiation,
                    pageCache: ChatPageCache(),
                    loadArtifact: { _, _, _, _ in throw CancellationError() }
                )
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 600, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: MountedPaginationHost(box: box, makeAdapter: makeAdapter, drafts: ChatDrafts(preferences: .inMemory(), namespace: "test.source.switch.")))
            window.contentView = hosting
            window.orderBack(nil)
            defer {
                savedContinuation?.resume()
                savedContinuation = nil
                nativeContinuation?.resume()
                nativeContinuation = nil
                window.contentView = nil
                window.close()
            }

            // Wait for initial native page and enabled Earlier Messages button.
            var deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, Self.findAccessibility("orbie-chat-earlier", in: hosting).map(Self.isAccessibilityEnabled) != true {
                try await Task.sleep(for: .milliseconds(25))
            }
            let earlierInitial = try #require(Self.findAccessibility("orbie-chat-earlier", in: hosting))
            #expect(Self.isAccessibilityEnabled(earlierInitial))

            // Switch Live Chat -> Saved Records while holding the Saved response.
            holdSaved = true
            box.pagination.switchSource(.saved)
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !savedStarted {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(50))
            if let earlierDuringSwitch = Self.findAccessibility("orbie-chat-earlier", in: hosting) {
                #expect(!Self.isAccessibilityEnabled(earlierDuringSwitch))
                try? Self.pressAccessibility(earlierDuringSwitch)
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(box.pagination.cursor == nil)
            #expect(!savedEndingAts.contains(nativeOlder))

            // Release Saved response; Earlier Messages re-enables and sends savedOlder.
            savedContinuation?.resume()
            savedContinuation = nil
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, Self.findAccessibility("orbie-chat-earlier", in: hosting).map(Self.isAccessibilityEnabled) != true {
                try await Task.sleep(for: .milliseconds(25))
            }
            let earlierSaved = try #require(Self.findAccessibility("orbie-chat-earlier", in: hosting))
            try Self.pressAccessibility(earlierSaved)
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !savedEndingAts.contains(savedOlder) {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(box.pagination.cursor == savedOlder && !savedEndingAts.contains(nativeOlder))

            // Wait until the earlier Saved page is loaded, then switch back to Live Chat while holding the Native response.
            box.pagination.returnToLatest()
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, Self.findAccessibility("orbie-chat-earlier", in: hosting).map(Self.isAccessibilityEnabled) != true {
                try await Task.sleep(for: .milliseconds(25))
            }
            holdNative = true
            nativeEndingBefores.removeAll()
            box.pagination.switchSource(.native)
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !nativeStarted {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(50))
            if let earlierDuringReverse = Self.findAccessibility("orbie-chat-earlier", in: hosting) {
                #expect(!Self.isAccessibilityEnabled(earlierDuringReverse))
                try? Self.pressAccessibility(earlierDuringReverse)
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(box.pagination.cursor == nil)
            #expect(!nativeEndingBefores.contains(savedOlder))
        }

        @Test
        func negotiatedReceiptRunsAndCheckButtonEnablesWhenHistoryFails() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let harness = Harness(kind: .orbieRole)
            let negotiation = OrbieChatNegotiation()
            let drafts = ChatDrafts(preferences: .inMemory(), namespace: "test.receipt.history.fail.")
            drafts.setText("Pending message", host: "pair-1", conversation: "orbie")
            let attempt = try drafts.beginSend(host: "pair-1", conversation: "orbie", hostID: harness.hostID, instance: harness.instance, creationID: harness.creationID, clearComposer: true)
            drafts.restoreUnconfirmedInput(attempt.id, host: "pair-1", conversation: "orbie")

            var probeStarted = false
            var probeContinuation: CheckedContinuation<Void, Never>?
            var savedFailures = 0
            var negotiatedReceiptCalls = 0
            var legacyReceiptCalls = 0

            let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { harness.generation }) { request in
                var response = OrbieChatResponse(hostID: harness.hostID)
                switch request.operation {
                case .snapshot where request.historySource == nil:
                    if !probeStarted {
                        probeStarted = true
                        await withCheckedContinuation { probeContinuation = $0 }
                    }
                    var snap = OrbieChatSnapshot(hostID: harness.hostID)
                    snap.sharedChatVersion = AgentChatWire.version
                    snap.capabilities = [.readOnlyHistory, .writeControls, .roleFollowUp]
                    snap.creationID = harness.creationID
                    snap.instance = harness.instance
                    snap.enabled = true
                    snap.hasCreation = true
                    // Returning .native while pagination requests .saved records negotiation then falls through to .saved read.
                    snap.historySource = .native
                    response.snapshot = snap
                case .snapshot where request.historySource == .saved:
                    savedFailures += 1
                    throw AgentWorkflowError("Saved history temporarily unavailable")
                case .chat(_, .receipt):
                    negotiatedReceiptCalls += 1
                    response.acceptedMessageID = attempt.id
                    response.acceptedMessageFailed = false
                    response.acceptedMessageStatus = .running
                case .receipt:
                    legacyReceiptCalls += 1
                default:
                    break
                }
                return response
            }
            let adapter = ChatSessionAdapter.orbieChat(
                endpoint: endpoint,
                conversationID: "orbie",
                expectedHostID: harness.hostID,
                title: "Orbie",
                modelSwitchHostID: "pair-1",
                negotiation: negotiation,
                pageCache: ChatPageCache(),
                loadArtifact: { _, _, _, _ in throw CancellationError() }
            )
            var pagination = ChatPaginationState()
            pagination.switchSource(.saved)
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: ChatConversationView(adapter: adapter, drafts: drafts, pagination: .constant(pagination), isVisible: true).environment(\.scenePhase, .active))
            window.contentView = hosting
            window.orderBack(nil)
            defer {
                probeContinuation?.resume()
                probeContinuation = nil
                window.contentView = nil
                window.close()
            }

            // Before probe completes, Check stays disabled (#2 preserved).
            var deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !(probeStarted && Self.findAccessibility("Check", in: hosting) != nil) {
                try await Task.sleep(for: .milliseconds(25))
            }
            let checkBefore = try #require(Self.findAccessibility("Check", in: hosting))
            #expect(!Self.isAccessibilityEnabled(checkBefore))

            // Let probe finish so negotiation is recorded, while Saved Records fetch keeps failing.
            probeContinuation?.resume()
            probeContinuation = nil
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, savedFailures == 0 {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(savedFailures >= 1 && negotiation.isRecorded(for: harness.generation))
            deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline, Self.findAccessibility("Check", in: hosting).map(Self.isAccessibilityEnabled) != true {
                try await Task.sleep(for: .milliseconds(25))
            }
            let checkAfter = try #require(Self.findAccessibility("Check", in: hosting))
            #expect(Self.isAccessibilityEnabled(checkAfter))

            // Automatic observeReceipt still polls and clears the unconfirmed attempt despite ongoing history failure.
            deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline, drafts.draft(host: "pair-1", conversation: "orbie").attempt != nil {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(negotiatedReceiptCalls >= 1 && legacyReceiptCalls == 0)
            #expect(drafts.draft(host: "pair-1", conversation: "orbie").attempt == nil)
        }

        @Test
        func menuPaginationCannotSkipMiddlePageWhileNewerIsInFlight() async throws {
            _ = NSApplication.shared
            let harness = Harness(kind: .orbieRole)
            let box = MountedPaginationBox()
            let negotiation = OrbieChatNegotiation()
            let c24 = UUID(), c12 = UUID()
            var latestAdopted: ChatPageSnapshot?
            var requestedBefores: [UUID?] = []
            var holdLatest = false
            var latestStarted = false
            var latestContinuation: CheckedContinuation<Void, Never>?
            var holdOldest = false
            var oldestStarted = false
            var oldestContinuation: CheckedContinuation<Void, Never>?
            var holdReconnect = false
            var reconnectStarted = false
            var reconnectContinuation: CheckedContinuation<Void, Never>?

            func makePage(before cursor: UUID?) -> [RichChatMessage] {
                let range: ClosedRange<Int> = if cursor == nil {
                    25...36
                } else if cursor == c24 {
                    13...24
                } else {
                    1...12
                }
                return range.map { RichChatMessage(id: UUID(), text: "M\($0)", answer: "A\($0)", source: .init(harness.instance)) }
            }

            let makeAdapter: @MainActor () -> ChatSessionAdapter = {
                let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { box.generation }) { request in
                    var response = OrbieChatResponse(hostID: harness.hostID)
                    if request.controlsOnly == true {
                        var snap = OrbieChatSnapshot(hostID: harness.hostID)
                        snap.sharedChatVersion = AgentChatWire.version
                        snap.capabilities = [.readOnlyHistory, .writeControls]
                        snap.creationID = harness.creationID
                        snap.instance = harness.instance
                        snap.enabled = true
                        snap.hasCreation = true
                        snap.historySource = .native
                        snap.chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
                        response.snapshot = snap
                        return response
                    }
                    let cursor: UUID? = switch request.operation {
                    case let .chat(_, .snapshot(endingBefore)): endingBefore
                    default: nil
                    }
                    if holdReconnect, !reconnectStarted {
                        reconnectStarted = true
                        await withCheckedContinuation { reconnectContinuation = $0 }
                    }
                    if holdLatest, cursor == nil, !latestStarted {
                        latestStarted = true
                        await withCheckedContinuation { latestContinuation = $0 }
                    }
                    if holdOldest, cursor == c12, !oldestStarted {
                        oldestStarted = true
                        await withCheckedContinuation { oldestContinuation = $0 }
                    }
                    requestedBefores.append(cursor)
                    var snap = OrbieChatSnapshot(hostID: harness.hostID)
                    snap.sharedChatVersion = AgentChatWire.version
                    snap.capabilities = [.readOnlyHistory, .writeControls]
                    snap.creationID = harness.creationID
                    snap.instance = harness.instance
                    snap.enabled = true
                    snap.hasCreation = true
                    snap.historySource = .native
                    var chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
                    chat.messages = makePage(before: cursor)
                    chat.olderPageBeforeID = cursor == nil ? c24 : (cursor == c24 ? c12 : nil)
                    snap.chat = chat
                    response.snapshot = snap
                    return response
                }
                return ChatSessionAdapter.orbieChat(
                    endpoint: endpoint,
                    conversationID: "orbie",
                    expectedHostID: harness.hostID,
                    title: "Orbie",
                    modelSwitchHostID: "pair-1",
                    negotiation: negotiation,
                    pageCache: ChatPageCache(),
                    loadArtifact: { _, _, _, _ in throw CancellationError() },
                    onSnapshotAdopted: { state in latestAdopted = state }
                )
            }

            // Mirrors MacOrbiePanelView / MacRemoteOrbieChatView menu eligibility helper.
            func menuCanPaginate(conversationID: String = "orbie") -> Bool {
                guard let snap = latestAdopted, snap.conversationID == conversationID else { return false }
                return box.pagination.canPaginate(snapshotSource: snap.source, conversationID: conversationID)
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: MountedPaginationHost(box: box, makeAdapter: makeAdapter, drafts: ChatDrafts(preferences: .inMemory(), namespace: "test.menu.skip.")))
            window.orderBack(nil)
            defer {
                latestContinuation?.resume()
                latestContinuation = nil
                oldestContinuation?.resume()
                oldestContinuation = nil
                reconnectContinuation?.resume()
                reconnectContinuation = nil
                window.contentView = nil
                window.close()
            }

            // Wait for M25-M36.
            var deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !(menuCanPaginate() && latestAdopted?.messages.first?.text == "M25") {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(latestAdopted?.olderCursor == c24)

            // Navigate to middle page M13-M24.
            box.pagination.loadEarlier(cursor: c24)
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !(menuCanPaginate() && latestAdopted?.messages.first?.text == "M13") {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(latestAdopted?.olderCursor == c12 && box.pagination.newerStack == [nil])

            // Click Newer (M25-M36) and hold its response; attempting menu Earlier (M1-M12) must be rejected.
            holdLatest = true
            requestedBefores.removeAll()
            let movedNewer = box.pagination.loadNewer(savedNewerCursor: nil, isLegacyV1: false)
            #expect(movedNewer)
            #expect(!menuCanPaginate())
            #expect(!menuCanPaginate(conversationID: "other"))
            #expect(!box.pagination.canPaginate(snapshotSource: .saved, conversationID: "orbie"))
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !latestStarted {
                try await Task.sleep(for: .milliseconds(25))
            }
            if menuCanPaginate(), let older = latestAdopted?.olderCursor {
                box.pagination.loadEarlier(cursor: older)
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(box.pagination.cursor == nil && box.pagination.newerStack.isEmpty)
            #expect(!requestedBefores.contains(c12))

            // Release M25-M36; clicking Earlier lands back on M13-M24 instead of skipping it.
            holdLatest = false
            latestContinuation?.resume()
            latestContinuation = nil
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !(menuCanPaginate() && latestAdopted?.messages.first?.text == "M25") {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(latestAdopted?.olderCursor == c24)
            box.pagination.loadEarlier(cursor: c24)
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !(menuCanPaginate() && latestAdopted?.messages.first?.text == "M13") {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(!requestedBefores.contains(c12))

            // In-flight Earlier also blocks both Earlier and Newer until adopted.
            holdOldest = true
            box.pagination.loadEarlier(cursor: c12)
            #expect(!menuCanPaginate())
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !oldestStarted {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(!menuCanPaginate())
            holdOldest = false
            oldestContinuation?.resume()
            oldestContinuation = nil
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !(menuCanPaginate() && latestAdopted?.messages.first?.text == "M1") {
                try await Task.sleep(for: .milliseconds(25))
            }

            // Reconnect generation change clears loaded pagination metadata until the new page adopts.
            holdReconnect = true
            box.generation = UUID()
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !reconnectStarted {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(!menuCanPaginate() && box.pagination.loadedRequestVersion == nil)
        }

        private static func findWebView(in view: NSView) -> WKWebView? {
            if let web = view as? WKWebView {
                return web
            }
            for subview in view.subviews {
                if let hit = findWebView(in: subview) {
                    return hit
                }
            }
            return nil
        }

        private static func waitForJS(_ web: WKWebView, _ expression: String, timeout: Duration = .seconds(8)) async throws {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if (try? await web.evaluateJavaScript(expression) as? Bool) == true {
                    return
                }
                try await Task.sleep(for: .milliseconds(40))
            }
            Issue.record("Timed out waiting for JS condition: \(expression)")
        }

        private static func tallMessages(prefix: String, count: Int = 8) -> [RichChatMessage] {
            let body = (1...14).map { "Line \($0): \(prefix) scrollable content paragraph." }.joined(separator: "\n\n")
            return (1...count).map { index in
                RichChatMessage(id: UUID(), text: "\(prefix)-\(index)", answer: body)
            }
        }

        @Test
        func switchingNativeConversationsInMountedPanelIsolatesScrollAndRestoresOriginal() async throws {
            _ = NSApplication.shared
            let harness = Harness(kind: .orbieRole)
            let box = MountedPaginationBox()
            let negotiation = OrbieChatNegotiation()
            let preferences = PreferencesService.inMemory()
            let drafts = ChatDrafts(preferences: preferences, namespace: "test.scroll.switch.")

            let creation1 = UUID()
            let creation2 = UUID()
            let instanceA = harness.instance
            let instanceB = AgentWorkflowInstance(
                hostID: harness.hostID,
                pluginID: "codex",
                processID: 101,
                processRuntimeID: "101:boot",
                workspacePane: harness.paneIdentity,
                paneID: "%10",
                conversationID: "conv-b",
                displayName: "Agent",
                workingDirectory: "/repo",
                capabilities: .init(maximumInputBytes: 32_000),
                readiness: .ready
            )
            let messagesA = Self.tallMessages(prefix: "SessionA")
            let messagesB = Self.tallMessages(prefix: "SessionB")
            let messagesSaved1 = Self.tallMessages(prefix: "SavedOne")
            let messagesSaved2 = Self.tallMessages(prefix: "SavedTwo")

            var activeCreation = creation1
            var activeInstance: AgentWorkflowInstance? = instanceA
            var activeNativeMessages = messagesA
            var activeSavedMessages = messagesSaved1

            let makeAdapter: @MainActor () -> ChatSessionAdapter = {
                let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { box.generation }) { request in
                    var response = OrbieChatResponse(hostID: harness.hostID)
                    var snap = OrbieChatSnapshot(hostID: harness.hostID)
                    snap.sharedChatVersion = AgentChatWire.version
                    snap.capabilities = [.readOnlyHistory, .writeControls]
                    snap.creationID = activeCreation
                    snap.instance = activeInstance
                    snap.enabled = true
                    snap.hasCreation = true
                    if request.historySource == .saved {
                        snap.historySource = .saved
                        snap.messages = activeSavedMessages
                    } else if let live = activeInstance {
                        snap.historySource = .native
                        var chat = AgentChatSnapshot(hostID: harness.hostID, instance: live)
                        chat.messages = activeNativeMessages
                        snap.chat = chat
                    } else {
                        snap.historySource = .saved
                        snap.messages = activeSavedMessages
                    }
                    response.snapshot = snap
                    return response
                }
                return ChatSessionAdapter.orbieChat(
                    endpoint: endpoint,
                    conversationID: "orbie",
                    expectedHostID: harness.hostID,
                    title: "Orbie",
                    modelSwitchHostID: "pair-1",
                    negotiation: negotiation,
                    pageCache: ChatPageCache(),
                    loadArtifact: { _, _, _, _ in throw CancellationError() }
                )
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 540, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: MountedPaginationHost(box: box, makeAdapter: makeAdapter, drafts: drafts))
            window.contentView = hosting
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            var web: WKWebView?
            let webDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < webDeadline, web == nil {
                web = Self.findWebView(in: hosting)
                try await Task.sleep(for: .milliseconds(30))
            }
            let webView = try #require(web)
            try await Self.waitForJS(webView, "document.body.textContent.includes('SessionA-1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4")

            // Scroll Session A to 320px and allow debounced scroll persistence to record it.
            _ = try await webView.evaluateJavaScript("window.scrollTo(0, 320); window.dispatchEvent(new Event('scroll')); true")
            try await Self.waitForJS(webView, "Math.abs(window.scrollY - 320) < 4 && !document.getElementById('latest').hidden")
            try await Task.sleep(for: .milliseconds(250))

            // Switch to first-time Session B inside the same mounted panel: must reset to bottom, not inherit 320px.
            activeInstance = instanceB
            activeNativeMessages = messagesB
            box.refreshRevision += 1
            try await Self.waitForJS(webView, "document.body.textContent.includes('SessionB-1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4 && document.getElementById('latest').hidden")
            // Explicitly persist bottom for Session B and verify Session A's saved position is untouched.
            _ = try await webView.evaluateJavaScript("document.getElementById('latest').click(); true")
            try await Task.sleep(for: .milliseconds(250))

            // Switch back to Session A: must restore A's 320px reading position.
            activeInstance = instanceA
            activeNativeMessages = messagesA
            box.refreshRevision += 1
            try await Self.waitForJS(webView, "document.body.textContent.includes('SessionA-1') && Math.abs(window.scrollY - 320) < 4 && !document.getElementById('latest').hidden")

            // Control: Saved view preserves reading position when same creationID transitions live -> archived.
            box.pagination.switchSource(.saved)
            try await Self.waitForJS(webView, "document.body.textContent.includes('SavedOne-1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4")
            _ = try await webView.evaluateJavaScript("window.scrollTo(0, 280); window.dispatchEvent(new Event('scroll')); true")
            try await Self.waitForJS(webView, "Math.abs(window.scrollY - 280) < 4 && !document.getElementById('latest').hidden")
            try await Task.sleep(for: .milliseconds(250))

            activeInstance = nil
            box.refreshRevision += 1
            try await Task.sleep(for: .milliseconds(250))
            let archivedScrollY = try #require(try await webView.evaluateJavaScript("window.scrollY") as? Double)
            #expect(abs(archivedScrollY - 280) < 4)

            // Recreated role (new creationID) resets to bottom instead of inheriting the previous creation's offset.
            activeCreation = creation2
            activeSavedMessages = messagesSaved2
            box.refreshRevision += 1
            try await Self.waitForJS(webView, "document.body.textContent.includes('SavedTwo-1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4 && document.getElementById('latest').hidden")
        }

        @Test
        func returningToLatestWaitsForPageLoadAndPreservesEarlierPageScrollPosition() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let harness = Harness(kind: .orbieRole)
            let box = MountedPaginationBox()
            let negotiation = OrbieChatNegotiation()
            let preferences = PreferencesService.inMemory()
            let drafts = ChatDrafts(preferences: preferences, namespace: "test.scroll.latest.wait.")
            let c24 = UUID()
            let latestMessages = Self.tallMessages(prefix: "LatestPage")
            let earlierMessages = Self.tallMessages(prefix: "EarlierPage")
            var holdLatest = false
            var latestInFlight = false
            var latestContinuation: CheckedContinuation<Void, Never>?

            let makeAdapter: @MainActor () -> ChatSessionAdapter = {
                let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { box.generation }) { request in
                    var response = OrbieChatResponse(hostID: harness.hostID)
                    var snap = OrbieChatSnapshot(hostID: harness.hostID)
                    snap.sharedChatVersion = AgentChatWire.version
                    snap.capabilities = [.readOnlyHistory, .writeControls]
                    snap.creationID = harness.creationID
                    snap.instance = harness.instance
                    snap.enabled = true
                    snap.hasCreation = true
                    snap.historySource = .native
                    var chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
                    switch request.operation {
                    case let .chat(_, .snapshot(endingBefore)) where endingBefore == c24:
                        chat.messages = earlierMessages
                        chat.olderPageBeforeID = nil
                    default:
                        if holdLatest, !latestInFlight {
                            latestInFlight = true
                            await withCheckedContinuation { latestContinuation = $0 }
                        }
                        chat.messages = latestMessages
                        chat.olderPageBeforeID = c24
                    }
                    snap.chat = chat
                    response.snapshot = snap
                    return response
                }
                return ChatSessionAdapter.orbieChat(
                    endpoint: endpoint,
                    conversationID: "orbie",
                    expectedHostID: harness.hostID,
                    title: "Orbie",
                    modelSwitchHostID: "pair-1",
                    negotiation: negotiation,
                    pageCache: ChatPageCache(),
                    loadArtifact: { _, _, _, _ in throw CancellationError() }
                )
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 540, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: MountedPaginationHost(box: box, makeAdapter: makeAdapter, drafts: drafts))
            window.contentView = hosting
            window.orderBack(nil)
            defer {
                latestContinuation?.resume()
                latestContinuation = nil
                window.contentView = nil
                window.close()
            }

            var web: WKWebView?
            let webDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < webDeadline, web == nil {
                web = Self.findWebView(in: hosting)
                try await Task.sleep(for: .milliseconds(30))
            }
            let webView = try #require(web)
            try await Self.waitForJS(webView, "document.body.textContent.includes('LatestPage-1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4")

            // Navigate to Earlier page M13-M24 and scroll to 450px.
            var deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, Self.findAccessibility("orbie-chat-earlier", in: hosting).map(Self.isAccessibilityEnabled) != true {
                try await Task.sleep(for: .milliseconds(25))
            }
            try Self.pressAccessibility(#require(Self.findAccessibility("orbie-chat-earlier", in: hosting)))
            try await Self.waitForJS(webView, "document.body.textContent.includes('EarlierPage-1')")
            _ = try await webView.evaluateJavaScript("window.scrollTo(0, 450); window.dispatchEvent(new Event('scroll')); true")
            try await Self.waitForJS(webView, "Math.abs(window.scrollY - 450) < 4 && !document.getElementById('latest').hidden")
            try await Task.sleep(for: .milliseconds(250))

            // Request Latest via Latest button while delaying the Host response.
            holdLatest = true
            latestInFlight = false
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, Self.findAccessibility("orbie-chat-latest", in: hosting).map(Self.isAccessibilityEnabled) != true {
                try await Task.sleep(for: .milliseconds(25))
            }
            try Self.pressAccessibility(#require(Self.findAccessibility("orbie-chat-latest", in: hosting)))
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !latestInFlight {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(250))
            let scrollWhileLoading = try #require(try await webView.evaluateJavaScript("window.scrollY") as? Double)
            #expect(abs(scrollWhileLoading - 450) < 4)

            // Release Latest page: latest renders at bottom.
            holdLatest = false
            latestContinuation?.resume()
            latestContinuation = nil
            try await Self.waitForJS(webView, "document.body.textContent.includes('LatestPage-1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4 && document.getElementById('latest').hidden")

            // Re-open Earlier page: saved 450px reading position must be intact.
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, Self.findAccessibility("orbie-chat-earlier", in: hosting).map(Self.isAccessibilityEnabled) != true {
                try await Task.sleep(for: .milliseconds(25))
            }
            try Self.pressAccessibility(#require(Self.findAccessibility("orbie-chat-earlier", in: hosting)))
            try await Self.waitForJS(webView, "document.body.textContent.includes('EarlierPage-1') && Math.abs(window.scrollY - 450) < 4 && !document.getElementById('latest').hidden")

            // Also verify Newer button stepping back to Latest waits for load and preserves Earlier page scroll.
            holdLatest = true
            latestInFlight = false
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, Self.findAccessibility("orbie-chat-newer", in: hosting).map(Self.isAccessibilityEnabled) != true {
                try await Task.sleep(for: .milliseconds(25))
            }
            try Self.pressAccessibility(#require(Self.findAccessibility("orbie-chat-newer", in: hosting)))
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !latestInFlight {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(250))
            let scrollDuringNewer = try #require(try await webView.evaluateJavaScript("window.scrollY") as? Double)
            #expect(abs(scrollDuringNewer - 450) < 4)
            holdLatest = false
            latestContinuation?.resume()
            latestContinuation = nil
            try await Self.waitForJS(webView, "document.body.textContent.includes('LatestPage-1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4 && document.getElementById('latest').hidden")

            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, Self.findAccessibility("orbie-chat-earlier", in: hosting).map(Self.isAccessibilityEnabled) != true {
                try await Task.sleep(for: .milliseconds(25))
            }
            try Self.pressAccessibility(#require(Self.findAccessibility("orbie-chat-earlier", in: hosting)))
            try await Self.waitForJS(webView, "document.body.textContent.includes('EarlierPage-1') && Math.abs(window.scrollY - 450) < 4 && !document.getElementById('latest').hidden")
        }

        @Test
        func externalMenuLatestAndNewerActionsMatchInlineScrollBehavior() async throws {
            _ = NSApplication.shared
            let harness = Harness(kind: .orbieRole)
            let box = MountedPaginationBox()
            let negotiation = OrbieChatNegotiation()
            let preferences = PreferencesService.inMemory()
            let drafts = ChatDrafts(preferences: preferences, namespace: "test.scroll.menu.latest.")
            let c24 = UUID()
            let latestMessages = Self.tallMessages(prefix: "MenuLatest")
            let earlierMessages = Self.tallMessages(prefix: "MenuEarlier")
            var holdLatest = false
            var latestInFlight = false
            var latestContinuation: CheckedContinuation<Void, Never>?

            let makeAdapter: @MainActor () -> ChatSessionAdapter = {
                let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { box.generation }) { request in
                    var response = OrbieChatResponse(hostID: harness.hostID)
                    var snap = OrbieChatSnapshot(hostID: harness.hostID)
                    snap.sharedChatVersion = AgentChatWire.version
                    snap.capabilities = [.readOnlyHistory, .writeControls]
                    snap.creationID = harness.creationID
                    snap.instance = harness.instance
                    snap.enabled = true
                    snap.hasCreation = true
                    snap.historySource = .native
                    var chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
                    switch request.operation {
                    case let .chat(_, .snapshot(endingBefore)) where endingBefore == c24:
                        chat.messages = earlierMessages
                        chat.olderPageBeforeID = nil
                    default:
                        if holdLatest, !latestInFlight {
                            latestInFlight = true
                            await withCheckedContinuation { latestContinuation = $0 }
                        }
                        chat.messages = latestMessages
                        chat.olderPageBeforeID = c24
                    }
                    snap.chat = chat
                    response.snapshot = snap
                    return response
                }
                return ChatSessionAdapter.orbieChat(
                    endpoint: endpoint,
                    conversationID: "orbie",
                    expectedHostID: harness.hostID,
                    title: "Orbie",
                    modelSwitchHostID: "pair-1",
                    negotiation: negotiation,
                    pageCache: ChatPageCache(),
                    loadArtifact: { _, _, _, _ in throw CancellationError() }
                )
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 540, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: MountedPaginationHost(box: box, makeAdapter: makeAdapter, drafts: drafts))
            window.contentView = hosting
            window.orderBack(nil)
            defer {
                latestContinuation?.resume()
                latestContinuation = nil
                window.contentView = nil
                window.close()
            }

            var web: WKWebView?
            let webDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < webDeadline, web == nil {
                web = Self.findWebView(in: hosting)
                try await Task.sleep(for: .milliseconds(30))
            }
            let webView = try #require(web)
            try await Self.waitForJS(webView, "document.body.textContent.includes('MenuLatest-1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4")

            // Scroll Latest page up to 665px and persist that offset.
            _ = try await webView.evaluateJavaScript("window.scrollTo(0, 665); window.dispatchEvent(new Event('scroll')); true")
            try await Self.waitForJS(webView, "Math.abs(window.scrollY - 665) < 4 && !document.getElementById('latest').hidden")
            try await Task.sleep(for: .milliseconds(250))

            // Navigate to Earlier page via external menu pagination and scroll to 450px.
            box.pagination.loadEarlier(cursor: c24)
            try await Self.waitForJS(webView, "document.body.textContent.includes('MenuEarlier-1')")
            _ = try await webView.evaluateJavaScript("window.scrollTo(0, 450); window.dispatchEvent(new Event('scroll')); true")
            try await Self.waitForJS(webView, "Math.abs(window.scrollY - 450) < 4 && !document.getElementById('latest').hidden")
            try await Task.sleep(for: .milliseconds(250))

            // Menu "Latest Messages" waits for load (preserving Earlier at 450px), then lands Latest at bottom (not 665px).
            holdLatest = true
            latestInFlight = false
            box.pagination.returnToLatest(scrollToBottom: true)
            box.refreshRevision += 1
            var deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !latestInFlight {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(250))
            let scrollWhileMenuLatestLoads = try #require(try await webView.evaluateJavaScript("window.scrollY") as? Double)
            #expect(abs(scrollWhileMenuLatestLoads - 450) < 4)

            holdLatest = false
            latestContinuation?.resume()
            latestContinuation = nil
            try await Self.waitForJS(webView, "document.body.textContent.includes('MenuLatest-1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4 && document.getElementById('latest').hidden")

            // Scroll Latest up to 665px again, then open Earlier (450px preserved) and return via menu "Newer Messages".
            _ = try await webView.evaluateJavaScript("window.scrollTo(0, 665); window.dispatchEvent(new Event('scroll')); true")
            try await Self.waitForJS(webView, "Math.abs(window.scrollY - 665) < 4 && !document.getElementById('latest').hidden")
            try await Task.sleep(for: .milliseconds(250))

            box.pagination.loadEarlier(cursor: c24)
            try await Self.waitForJS(webView, "document.body.textContent.includes('MenuEarlier-1') && Math.abs(window.scrollY - 450) < 4 && !document.getElementById('latest').hidden")

            holdLatest = true
            latestInFlight = false
            let steppedToLatest = box.pagination.loadNewer(savedNewerCursor: nil, isLegacyV1: false, scrollToBottomOnLatest: true)
            #expect(steppedToLatest)
            deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !latestInFlight {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(250))
            let scrollWhileMenuNewerLoads = try #require(try await webView.evaluateJavaScript("window.scrollY") as? Double)
            #expect(abs(scrollWhileMenuNewerLoads - 450) < 4)

            holdLatest = false
            latestContinuation?.resume()
            latestContinuation = nil
            try await Self.waitForJS(webView, "document.body.textContent.includes('MenuLatest-1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4 && document.getElementById('latest').hidden")

            // Already on Latest page scrolled up to 665px: menu "Latest Messages" scrolls immediately to bottom.
            _ = try await webView.evaluateJavaScript("window.scrollTo(0, 665); window.dispatchEvent(new Event('scroll')); true")
            try await Self.waitForJS(webView, "Math.abs(window.scrollY - 665) < 4 && !document.getElementById('latest').hidden")
            try await Task.sleep(for: .milliseconds(250))
            box.pagination.returnToLatest(scrollToBottom: true)
            box.refreshRevision += 1
            try await Self.waitForJS(webView, "scrollY + innerHeight >= document.documentElement.scrollHeight - 4 && document.getElementById('latest').hidden")

            // Control: implicit returnToLatest() leaves latestJumpID nil.
            var control = ChatPaginationState()
            control.loadEarlier(cursor: c24)
            control.returnToLatest()
            #expect(control.latestJumpID == nil)
        }

        @Test
        func rebuildingPanelWithSharedPaginationDoesNotReplayConsumedLatestJump() async throws {
            _ = NSApplication.shared
            let harness = Harness(kind: .orbieRole)
            let box = MountedPaginationBox()
            let negotiation = OrbieChatNegotiation()
            let preferences = PreferencesService.inMemory()
            let drafts = ChatDrafts(preferences: preferences, namespace: "test.scroll.rebuild.")
            let c24 = UUID()
            let latestMessages = Self.tallMessages(prefix: "RebuildLatest")
            let earlierMessages = Self.tallMessages(prefix: "RebuildEarlier")

            // Unit control: clearLatestJump ignores mismatched IDs and preserves requestVersion.
            var stateControl = ChatPaginationState()
            stateControl.returnToLatest(scrollToBottom: true)
            let versionBeforeClear = stateControl.requestVersion
            let jumpControl = try #require(stateControl.latestJumpID)
            stateControl.clearLatestJump(UUID())
            #expect(stateControl.latestJumpID == jumpControl)
            stateControl.clearLatestJump(jumpControl)
            #expect(stateControl.latestJumpID == nil && stateControl.requestVersion == versionBeforeClear)

            let makeAdapter: @MainActor () -> ChatSessionAdapter = {
                let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { box.generation }) { request in
                    var response = OrbieChatResponse(hostID: harness.hostID)
                    var snap = OrbieChatSnapshot(hostID: harness.hostID)
                    snap.sharedChatVersion = AgentChatWire.version
                    snap.capabilities = [.readOnlyHistory, .writeControls]
                    snap.creationID = harness.creationID
                    snap.instance = harness.instance
                    snap.enabled = true
                    snap.hasCreation = true
                    snap.historySource = .native
                    var chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
                    switch request.operation {
                    case let .chat(_, .snapshot(endingBefore)) where endingBefore == c24:
                        chat.messages = earlierMessages
                        chat.olderPageBeforeID = nil
                    default:
                        chat.messages = latestMessages
                        chat.olderPageBeforeID = c24
                    }
                    snap.chat = chat
                    response.snapshot = snap
                    return response
                }
                return ChatSessionAdapter.orbieChat(
                    endpoint: endpoint,
                    conversationID: "orbie",
                    expectedHostID: harness.hostID,
                    title: "Orbie",
                    modelSwitchHostID: "pair-1",
                    negotiation: negotiation,
                    pageCache: ChatPageCache(),
                    loadArtifact: { _, _, _, _ in throw CancellationError() }
                )
            }

            func mountPanel() async throws -> (NSWindow, WKWebView) {
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 540, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let hosting = NSHostingView(rootView: MountedPaginationHost(box: box, makeAdapter: makeAdapter, drafts: drafts))
                window.contentView = hosting
                window.orderBack(nil)
                var web: WKWebView?
                let deadline = ContinuousClock.now + .seconds(5)
                while ContinuousClock.now < deadline, web == nil {
                    web = Self.findWebView(in: hosting)
                    try await Task.sleep(for: .milliseconds(30))
                }
                return try (window, #require(web))
            }

            // Path 1: Immediate latest jump on Latest page -> scroll up to 666px -> close & rebuild panel -> must restore 666px.
            var (window, webView) = try await mountPanel()
            defer {
                window.contentView = nil
                window.close()
            }
            try await Self.waitForJS(webView, "document.body.textContent.includes('RebuildLatest-1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4")
            _ = try await webView.evaluateJavaScript("window.scrollTo(0, 666); window.dispatchEvent(new Event('scroll')); true")
            try await Self.waitForJS(webView, "Math.abs(window.scrollY - 666) < 4 && !document.getElementById('latest').hidden")
            try await Task.sleep(for: .milliseconds(250))

            box.pagination.returnToLatest(scrollToBottom: true)
            try await Self.waitForJS(webView, "scrollY + innerHeight >= document.documentElement.scrollHeight - 4 && document.getElementById('latest').hidden")
            #expect(box.pagination.latestJumpID == nil)

            _ = try await webView.evaluateJavaScript("window.scrollTo(0, 666); window.dispatchEvent(new Event('scroll')); true")
            try await Self.waitForJS(webView, "Math.abs(window.scrollY - 666) < 4 && !document.getElementById('latest').hidden")
            try await Task.sleep(for: .milliseconds(250))

            window.contentView = nil
            window.close()
            (window, webView) = try await mountPanel()
            try await Self.waitForJS(webView, "document.body.textContent.includes('RebuildLatest-1') && Math.abs(window.scrollY - 666) < 4 && !document.getElementById('latest').hidden")

            // Path 2: Deferred latest jump from Earlier page -> scroll up to 666px -> close & rebuild panel -> must restore 666px.
            box.pagination.loadEarlier(cursor: c24)
            try await Self.waitForJS(webView, "document.body.textContent.includes('RebuildEarlier-1')")
            box.pagination.returnToLatest(scrollToBottom: true)
            try await Self.waitForJS(webView, "document.body.textContent.includes('RebuildLatest-1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4 && document.getElementById('latest').hidden")
            #expect(box.pagination.latestJumpID == nil)

            _ = try await webView.evaluateJavaScript("window.scrollTo(0, 666); window.dispatchEvent(new Event('scroll')); true")
            try await Self.waitForJS(webView, "Math.abs(window.scrollY - 666) < 4 && !document.getElementById('latest').hidden")
            try await Task.sleep(for: .milliseconds(250))

            window.contentView = nil
            window.close()
            (window, webView) = try await mountPanel()
            try await Self.waitForJS(webView, "document.body.textContent.includes('RebuildLatest-1') && Math.abs(window.scrollY - 666) < 4 && !document.getElementById('latest').hidden")
        }
    #endif

    @Test
    func orbieAdapterForwardsCreationIDAndProbesWithoutCursorOnReconnectAndHitsCache() async throws {
        let harness = Harness(kind: .orbieRole)
        let negotiation = OrbieChatNegotiation()
        let cache = ChatPageCache()
        let nativeCursor = UUID()
        var currentGen = UUID()
        var hostIsV2 = true
        var recorded: [ManageOrbieChat] = []

        let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { currentGen }) { request in
            recorded.append(request)
            var response = OrbieChatResponse(hostID: harness.hostID)
            var snap = OrbieChatSnapshot(hostID: harness.hostID)
            snap.creationID = harness.creationID
            snap.instance = harness.instance
            snap.enabled = true
            snap.hasCreation = true
            if hostIsV2 {
                snap.sharedChatVersion = AgentChatWire.version
                snap.capabilities = [.readOnlyHistory, .writeControls, .roleFollowUp]
                if case let .snapshot(_, endingAt?) = request.operation {
                    throw AgentWorkflowError("Unexpected endingAt cursor \(endingAt) during probe")
                }
                if case .chat(_, .snapshot) = request.operation {
                    snap.historySource = .native
                    var chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
                    chat.messages = [.init(id: UUID(), text: "Earlier", answer: "Native page", source: .init(harness.instance))]
                    snap.chat = chat
                } else {
                    snap.historySource = .native
                    var chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
                    chat.messages = [.init(id: nativeCursor, text: "Latest", answer: "Native latest", source: .init(harness.instance))]
                    snap.chat = chat
                }
            } else {
                snap.messages = [.init(id: UUID(), text: "V1", answer: "Saved", source: .init(harness.instance))]
            }
            if case .chat(_, .stageAttachments) = request.operation {
                response.attachmentPaths = ["/tmp/a.png"]
            }
            response.snapshot = snap
            return response
        }

        let adapter = ChatSessionAdapter.orbieChat(
            endpoint: endpoint,
            conversationID: "orbie",
            expectedHostID: harness.hostID,
            expectedCreationID: harness.creationID,
            expectedInstance: harness.instance,
            title: "Orbie",
            modelSwitchHostID: "pair-1",
            negotiation: negotiation,
            pageCache: cache,
            loadArtifact: { _, _, _, _ in throw CancellationError() }
        )

        // Initial probe on G1 + save native cache.
        var pagination = ChatPaginationState()
        let first = try #require(try await adapter.loadSnapshot(pagination, nil, nil, nil, false, false))
        #expect(recorded.count == 1 && negotiation.hasRecorded)
        adapter.saveCachedPreview(first, pagination)

        // #10: Fresh unnegotiated adapter with matching expectedCreationID/expectedInstance hits native cache.
        let freshAdapter = ChatSessionAdapter.orbieChat(
            endpoint: endpoint,
            conversationID: "orbie",
            expectedHostID: harness.hostID,
            expectedCreationID: harness.creationID,
            expectedInstance: harness.instance,
            title: "Orbie",
            modelSwitchHostID: "pair-1",
            negotiation: OrbieChatNegotiation(),
            pageCache: cache,
            loadArtifact: { _, _, _, _ in throw CancellationError() }
        )
        #expect(freshAdapter.loadCachedPreview(pagination, nil)?.messages.first?.answer == "Native latest")

        // #10: Mismatched creationID misses cache.
        let wrongCreationAdapter = ChatSessionAdapter.orbieChat(
            endpoint: endpoint,
            conversationID: "orbie",
            expectedHostID: harness.hostID,
            expectedCreationID: UUID(),
            expectedInstance: harness.instance,
            title: "Orbie",
            modelSwitchHostID: "pair-1",
            negotiation: OrbieChatNegotiation(),
            pageCache: cache,
            loadArtifact: { _, _, _, _ in throw CancellationError() }
        )
        #expect(wrongCreationAdapter.loadCachedPreview(pagination, nil) == nil)

        // #1: respond, interrupt, stageAttachments forward creationID.
        _ = try await adapter.respond("req-1", .askUserQuestion(answers: []), harness.instance, harness.hostID, harness.creationID)
        _ = try await adapter.interrupt(harness.instance, harness.hostID, harness.creationID)
        _ = try await adapter.stageAttachments?([.init(name: "a.png", data: Data([1]))], harness.instance, harness.creationID)
        let mutationCreationIDs = recorded.suffix(3).map(\.expectedCreationID)
        #expect(mutationCreationIDs == [harness.creationID, harness.creationID, harness.creationID])

        // #7: Reconnect while browsing earlier native page probes with endingAt == nil first, then reads earlier native page.
        pagination.loadEarlier(cursor: nativeCursor)
        recorded.removeAll()
        currentGen = UUID()
        let recovered = try #require(try await adapter.loadSnapshot(pagination, nil, harness.hostID, .native, false, false))
        #expect(recorded.count == 2)
        if case let .snapshot(_, endingAt) = recorded[0].operation {
            #expect(endingAt == nil)
        } else {
            Issue.record("Expected cursorless probe first")
        }
        if case let .chat(_, .snapshot(endingBefore)) = recorded[1].operation {
            #expect(endingBefore == nativeCursor)
        } else {
            Issue.record("Expected negotiated native snapshot after probe")
        }
        #expect(recovered.messages.first?.answer == "Native page")

        // #7: Reconnect to downgraded v1 Host while on native page returns latest v1 page without sending native cursor.
        hostIsV2 = false
        recorded.removeAll()
        currentGen = UUID()
        let downgraded = try #require(try await adapter.loadSnapshot(pagination, nil, harness.hostID, .native, false, false))
        #expect(downgraded.isLegacyV1 && recorded.count == 1)
        if case let .snapshot(_, endingAt) = recorded[0].operation {
            #expect(endingAt == nil)
        } else {
            Issue.record("Expected cursorless probe on downgrade")
        }

        // #7 control: steady-state v1 pagination uses a single request with saved cursor.
        let savedCursor = UUID()
        var savedPage = ChatPaginationState()
        savedPage.loadEarlier(cursor: savedCursor)
        recorded.removeAll()
        _ = try await adapter.loadSnapshot(savedPage, downgraded, harness.hostID, .saved, false, false)
        #expect(recorded.count == 1)
        if case let .snapshot(_, endingAt) = recorded[0].operation {
            #expect(endingAt == savedCursor)
        } else {
            Issue.record("Expected direct v1 snapshot when already recorded")
        }
    }

    @Test
    func orbieReceiptWithholdsLegacyV1UntilNegotiated() async throws {
        let harness = Harness(kind: .orbieRole)
        let negotiation = OrbieChatNegotiation()
        var currentGen = UUID()
        var hostIsV2 = true
        var ops: [ManageOrbieChat.Operation] = []
        let attempt = OrbieChatSendAttempt(id: UUID(), text: "Hello", hostID: harness.hostID, creationID: harness.creationID, instance: harness.instance)

        let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { currentGen }) { request in
            ops.append(request.operation)
            var response = OrbieChatResponse(hostID: harness.hostID)
            switch request.operation {
            case .snapshot:
                var snap = OrbieChatSnapshot(hostID: harness.hostID)
                snap.creationID = harness.creationID
                snap.instance = harness.instance
                snap.enabled = true
                snap.hasCreation = true
                snap.historySource = .saved
                if hostIsV2 {
                    snap.sharedChatVersion = AgentChatWire.version
                    snap.capabilities = [.readOnlyHistory, .writeControls]
                }
                response.snapshot = snap
            case .receipt:
                response.acceptedMessageID = attempt.id
            case .chat(_, .receipt):
                break
            default:
                break
            }
            return response
        }
        let adapter = ChatSessionAdapter.orbieChat(
            endpoint: endpoint, conversationID: "orbie", expectedHostID: harness.hostID,
            title: "Orbie", modelSwitchHostID: "pair-1", negotiation: negotiation, pageCache: ChatPageCache(),
            loadArtifact: { _, _, _, _ in throw CancellationError() }
        )

        // Before negotiation, receipt sends nothing instead of falling back to v1.
        let before = try await adapter.receipt(attempt)
        #expect(before.acceptedMessageID == nil && ops.isEmpty)

        // After v2 probe, receipt uses negotiated .chat(.receipt).
        _ = try await adapter.loadSnapshot(ChatPaginationState(), nil, harness.hostID, nil, false, false)
        ops.removeAll()
        let v2 = try await adapter.receipt(attempt)
        #expect(v2.acceptedMessageID == nil && ops.count == 1)
        if case let .chat(_, .receipt(id)) = ops[0] {
            #expect(id == attempt.id)
        } else {
            Issue.record("Expected negotiated .chat(.receipt)")
        }

        // After reconnect generation change, receipt waits again.
        currentGen = UUID()
        hostIsV2 = false
        ops.removeAll()
        let reconnecting = try await adapter.receipt(attempt)
        #expect(reconnecting.acceptedMessageID == nil && ops.isEmpty)

        // Control: once confirmed to be a real v1 Host, receipt uses legacy .receipt.
        _ = try await adapter.loadSnapshot(ChatPaginationState(), nil, harness.hostID, nil, false, false)
        ops.removeAll()
        let v1 = try await adapter.receipt(attempt)
        #expect(v1.acceptedMessageID == attempt.id && ops.count == 1)
        if case let .receipt(_, id) = ops[0] {
            #expect(id == attempt.id)
        } else {
            Issue.record("Expected legacy .receipt for confirmed v1 Host")
        }
    }

    @Test
    func remoteCacheReusesRememberedBindingWithinGenerationAndIsolatesChanges() async throws {
        let harness = Harness(kind: .orbieRole)
        let cache = ChatPageCache()
        var currentGen = UUID()
        var activeCreationID = harness.creationID
        var returnEmptyNative = false

        let endpoint = OrbieChatEndpoint(id: "pair-1", name: "Host", connected: { true }, supported: { true }, generation: { currentGen }) { request in
            var response = OrbieChatResponse(hostID: harness.hostID)
            var snap = OrbieChatSnapshot(hostID: harness.hostID)
            snap.sharedChatVersion = AgentChatWire.version
            snap.capabilities = [.readOnlyHistory, .writeControls]
            snap.creationID = activeCreationID
            snap.instance = harness.instance
            snap.enabled = true
            snap.hasCreation = true
            if request.historySource == .saved {
                snap.historySource = .saved
                snap.messages = [.init(id: UUID(), text: "S", answer: "Saved cached", source: .init(harness.instance))]
            } else {
                snap.historySource = .native
                var chat = AgentChatSnapshot(hostID: harness.hostID, instance: harness.instance)
                chat.messages = returnEmptyNative ? [] : [.init(id: UUID(), text: "N", answer: "Native cached", source: .init(harness.instance))]
                snap.chat = chat
            }
            response.snapshot = snap
            return response
        }

        func makeRemoteAdapter(
            conversationID: String = "orbie",
            expectedHostID: UUID? = nil,
            expectedCreationID: UUID? = nil,
            paneForInstance: @escaping @MainActor (AgentWorkflowInstance?) -> PaneState? = { _ in nil }
        ) -> ChatSessionAdapter {
            ChatSessionAdapter.orbieChat(
                endpoint: endpoint,
                conversationID: conversationID,
                expectedHostID: expectedHostID,
                expectedCreationID: expectedCreationID,
                title: "Orbie",
                modelSwitchHostID: "pair-1",
                negotiation: OrbieChatNegotiation(),
                pageCache: cache,
                paneForInstance: paneForInstance,
                loadArtifact: { _, _, _, _ in throw CancellationError() }
            )
        }

        let initial = makeRemoteAdapter()
        let nativePagination = ChatPaginationState()
        let nativePage = try #require(try await initial.loadSnapshot(nativePagination, nil, nil, nil, false, false))
        initial.saveCachedPreview(nativePage, nativePagination)

        var savedPagination = ChatPaginationState()
        savedPagination.switchSource(.saved)
        let savedPage = try #require(try await initial.loadSnapshot(savedPagination, nil, nil, nil, false, false))
        initial.saveCachedPreview(savedPage, savedPagination)

        // Fresh remote adapter without expectedCreationID/expectedInstance (and even expectedHostID == nil) hits both native and saved.
        let reopened = makeRemoteAdapter()
        #expect(reopened.loadCachedPreview(nativePagination, nil)?.messages.first?.answer == "Native cached")
        #expect(reopened.loadCachedPreview(savedPagination, nil)?.messages.first?.answer == "Saved cached")
        #expect(makeRemoteAdapter(expectedHostID: harness.hostID).loadCachedPreview(nativePagination, nil)?.messages.first?.answer == "Native cached")

        // Mismatched expectedHostID, conversationID, or explicit expectedCreationID misses.
        #expect(makeRemoteAdapter(expectedHostID: UUID()).loadCachedPreview(nativePagination, nil) == nil)
        #expect(makeRemoteAdapter(conversationID: "other").loadCachedPreview(nativePagination, nil) == nil)
        #expect(makeRemoteAdapter(expectedCreationID: UUID()).loadCachedPreview(nativePagination, nil) == nil)

        // paneForInstance matching pane hits; changed runtime, session, or workingDirectory misses.
        let matchingPane = harness.pane
        #expect(makeRemoteAdapter(paneForInstance: { _ in matchingPane }).loadCachedPreview(nativePagination, nil)?.messages.first?.answer == "Native cached")
        var movedPane = matchingPane
        movedPane.currentPath = "/other"
        #expect(makeRemoteAdapter(paneForInstance: { _ in movedPane }).loadCachedPreview(nativePagination, nil) == nil)
        var replacedPane = matchingPane
        replacedPane.agentSession?.processRuntimeID = "999:new"
        #expect(makeRemoteAdapter(paneForInstance: { _ in replacedPane }).loadCachedPreview(nativePagination, nil) == nil)
        var switchedSessionPane = matchingPane
        switchedSessionPane.claudeSessionID = "conv-2"
        #expect(makeRemoteAdapter(paneForInstance: { _ in switchedSessionPane }).loadCachedPreview(nativePagination, nil) == nil)

        // Generation change misses.
        let originalGen = currentGen
        currentGen = UUID()
        #expect(makeRemoteAdapter().loadCachedPreview(nativePagination, nil) == nil)
        currentGen = originalGen

        // Verified empty snapshot with a new creationID replaces remembered binding so old cache no longer hits.
        activeCreationID = UUID()
        returnEmptyNative = true
        _ = try await makeRemoteAdapter().loadSnapshot(nativePagination, nil, nil, nil, false, false)
        #expect(makeRemoteAdapter().loadCachedPreview(nativePagination, nil) == nil)

        // Control: local adapter never falls back to remembered binding when expected identity is omitted.
        let localEndpoint = OrbieChatEndpoint.local { _ in OrbieChatResponse(hostID: harness.hostID) }
        let localAdapter = ChatSessionAdapter.orbieChat(
            endpoint: localEndpoint, conversationID: "orbie", expectedHostID: harness.hostID,
            title: "Orbie", modelSwitchHostID: "local", negotiation: OrbieChatNegotiation(), pageCache: cache,
            loadArtifact: { _, _, _, _ in throw CancellationError() }
        )
        #expect(localAdapter.loadCachedPreview(nativePagination, nil) == nil)
    }

    @Test(arguments: [AdapterKind.agentTab, .orbieRole])
    func scrollStatePersistsAcrossColdStoreReloadsAndIsolatesConversations(kind: AdapterKind) {
        let preferences = PreferencesService.inMemory()
        let firstMessage = UUID()
        let creationA = UUID()
        let creationB = UUID()
        let routeKey = kind == .agentTab
            ? "pair-1:server-1:pane-1:agent-chat-draft:native:latest"
            : "pair-1:orbie:orbie-composer:native:latest"

        let writer = ChatScrollStateStore(preferences: preferences)
        let saved = ChatScrollPosition(
            follow: false,
            anchorMessageID: firstMessage,
            anchorOffsetTop: -320.5,
            scrollY: 940.0,
            conversationID: "conv-a",
            creationID: kind == .orbieRole ? creationA : nil
        )
        writer.save(saved, for: routeKey)

        // Fresh store simulates app cold launch reading from persisted preferences.
        let reader = ChatScrollStateStore(preferences: preferences)
        #expect(reader.position(for: routeKey, conversationID: "conv-a", creationID: kind == .orbieRole ? creationA : nil) == saved)
        // New conversation or recreated role does not inherit the old scroll offset.
        #expect(reader.position(for: routeKey, conversationID: "conv-b", creationID: kind == .orbieRole ? creationA : nil) == nil)
        if kind == .orbieRole {
            #expect(reader.position(for: routeKey, conversationID: nil, creationID: creationB) == nil)
        }

        // Explicitly returning to latest persists follow == true and clears anchor.
        reader.save(.following(conversationID: "conv-a", creationID: kind == .orbieRole ? creationA : nil), for: routeKey)
        let afterLatest = ChatScrollStateStore(preferences: preferences).position(
            for: routeKey,
            conversationID: "conv-a",
            creationID: kind == .orbieRole ? creationA : nil
        )
        #expect(afterLatest?.follow == true && afterLatest?.anchorMessageID == nil)
    }

    @Test
    func artifactReaderSupportsMarkdownAndMermaidWithRevisionValidation() async throws {
        #expect(AgentChatArtifactReader.isSupported(path: "outputs/chat-248b/chat.md", kind: .markdown))
        #expect(AgentChatArtifactReader.isSupported(path: "docs/notes.markdown", kind: .markdown))
        #expect(!AgentChatArtifactReader.isSupported(path: "outputs/chat-248b/chat.md", kind: .html))
        #expect(AgentChatArtifactReader.isSupported(path: "outputs/flow.mmd", kind: .mermaid))
        #expect(AgentChatArtifactReader.isSupported(path: "outputs/flow.mermaid", kind: .mermaid))
        #expect(!AgentChatArtifactReader.isSupported(path: "outputs/flow.mmd", kind: .markdown))

        let reader = AgentChatArtifactReader()
        let hostID = UUID()
        let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instance = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 10, processRuntimeID: "rt-1", workspacePane: pane,
            paneID: "%1", conversationID: "conv-1", displayName: "Agent", workingDirectory: "/repo",
            capabilities: nil, readiness: .ready
        )
        let context = RepositoryFileContext(pluginID: "codex", sessionID: "conv-1", projectDirectory: "/repo")
        let mdBytes = Data("# Hello\n\nBody".utf8)
        let mmdBytes = Data("flowchart LR\nA-->B".utf8)
        let mdEntry = FileBrowserEntry(path: "/repo/outputs/chat.md", name: "chat.md", kind: .markdown, size: mdBytes.count, revision: "rev-1")
        let mmdEntry = FileBrowserEntry(path: "/repo/outputs/flow.mmd", name: "flow.mmd", kind: .text, size: mmdBytes.count, revision: "rev-2")

        let source = FileBrowserSource(id: "test-remote", paneID: "%1", connectionID: UUID()) { operation in
            switch operation {
            case let .repositoryInfo(path, _):
                if path == "outputs/chat.md" {
                    return .info(mdEntry)
                }
                if path == "outputs/flow.mmd" {
                    return .info(mmdEntry)
                }
                throw FileBrowserError.message("Missing file")
            case let .read(path, _, _):
                if path == "/repo/outputs/chat.md" {
                    return .chunk(.init(path: path, revision: "rev-1", offset: 0, data: mdBytes))
                }
                return .chunk(.init(path: path, revision: "rev-2", offset: 0, data: mmdBytes))
            default:
                throw FileBrowserError.message("Unexpected operation")
            }
        }

        let loadedMD = try await reader.load("outputs/chat.md", messageID: UUID(), instance: instance, context: context, source: source)
        #expect(loadedMD == mdBytes)
        let loadedMMD = try await reader.load("outputs/flow.mmd", messageID: UUID(), instance: instance, context: context, source: source)
        #expect(loadedMMD == mmdBytes)
    }
}

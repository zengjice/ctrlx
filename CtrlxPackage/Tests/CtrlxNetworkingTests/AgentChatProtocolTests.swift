import Foundation
import Testing
@testable import CtrlxNetworking

struct AgentChatProtocolTests {
    private let target = AgentChatTarget(workspacePane: .init(serverID: "test", sessionID: UUID(), windowID: UUID(), paneID: UUID()), pluginID: "antigravity", conversationID: "native")

    @Test
    func controlsOnlyHintIsOptionalAndCannotReuseAHistoryCacheEntry() throws {
        let full = ManageAgentChat(.snapshot(endingBefore: nil), target: target)
        let controls = ManageAgentChat(.snapshot(endingBefore: nil), target: target, controlsOnly: true)
        let fullCommand = CommandMessage(paneId: "%1", command: full.commandType)
        let controlsCommand = CommandMessage(paneId: "%1", command: controls.commandType)
        #expect(fullCommand.conditionalReadKey != controlsCommand.conditionalReadKey)
        #expect(try JSONDecoder().decode(ManageAgentChat.self, from: JSONEncoder().encode(full)).controlsOnly == nil)
        #expect(try JSONDecoder().decode(ManageAgentChat.self, from: JSONEncoder().encode(controls)).controlsOnly == true)
        var values = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(controls)) as? [String: Any])
        values.removeValue(forKey: "controlsOnly")
        #expect(try JSONDecoder().decode(ManageAgentChat.self, from: JSONSerialization.data(withJSONObject: values)).controlsOnly == nil)
    }

    @Test
    func replyBoundariesAreAdditiveAndKeepTheOriginalAnswer() throws {
        struct LegacyReply: Decodable {
            let answer: String
        }
        let reply = RichChatMessage(id: UUID(), text: "Check", answer: "🧪\n\nDone", answerSegmentStarts: [4])
        let data = try JSONEncoder().encode(reply)
        #expect(try JSONDecoder().decode(RichChatMessage.self, from: data) == reply)
        #expect(try JSONDecoder().decode(LegacyReply.self, from: data).answer == reply.answer)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "answerSegmentStarts")
        let decoded = try JSONDecoder().decode(RichChatMessage.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.answer == reply.answer && decoded.answerSegmentStarts == nil)
    }

    @Test
    func capabilityIsAdditiveAndSurvivesPairRebinding() throws {
        let legacy = SessionStateMessage(pairId: "host", paneStates: [:])
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(legacy)).agentChatVersion == nil)
        let current = SessionStateMessage(pairId: "host", paneStates: [:], agentChatVersion: AgentChatWire.version)
        #expect(current.withPairId("viewer").agentChatVersion == AgentChatWire.version)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(current)).agentChatVersion == AgentChatWire.version)
    }

    @Test
    func nativeChatCommandsRoundTripAndOnlyReadsUseConditionalCaching() throws {
        let source = AgentWorkflowInstance(hostID: UUID(), pluginID: target.pluginID, processID: 42, processRuntimeID: "old-runtime", workspacePane: target.workspacePane, paneID: "%1", conversationID: "old-native", displayName: "dev", workingDirectory: "/fixture", capabilities: nil, readiness: .ready)
        let operations: [ManageAgentChat.Operation] = [.snapshot(endingBefore: nil), .receipt(UUID()), .send(id: UUID(), text: "中文 🧪"), .respond(requestID: "question", response: .askUserQuestion(answers: [])), .interrupt, .insertCommand("/model"), .stageAttachments([.init(name: "test.txt", data: Data("hello".utf8))]), .stopWaiting(.init(id: UUID(), instance: source))]
        for operation in operations {
            let command = CommandMessage(paneId: "%1", command: .manageAgentChat(.init(operation, target: target)))
            #expect(try JSONDecoder().decode(CommandMessage.self, from: JSONEncoder().encode(command)).command == command.command)
            #expect((command.conditionalReadKey == nil) == operation.isMutation)
            #expect(WebSocketMessage.command(command).trafficClass == (operation.isMutation ? .interactive : .background))
        }
        let response = CommandResponseMessage(commandId: UUID(), success: true, agentChat: .init(hostID: UUID()))
        let cached = try #require(ConditionalReadResponse(response))
        let request = CommandMessage(paneId: "%1", command: .manageAgentChat(.init(.snapshot(endingBefore: nil), target: target)), knownResponseID: cached.contentID)
        let reduced = response.omittingUnchangedRead(for: request)
        #expect(reduced.agentChat == nil && reduced.unchangedResponseID == cached.contentID)
        #expect(try reduced.restoringRead(from: cached, requestedID: cached.contentID).agentChat == response.agentChat)
    }

    @Test
    func maximumAttachmentBatchFitsTheEncryptedTransport() throws {
        let file = DroppedFile(name: "quoted \" file.txt", data: Data(repeating: 255, count: SendDroppedFiles.maxRawBytes))
        let request = ManageAgentChat(.stageAttachments([file]), target: target)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        #expect(try encoder.encode(request).count <= request.maximumEncodedBytes)
        let command = CommandMessage(paneId: "%1", command: request.commandType)
        #expect(try RelayPayloadLimits.encryptedFrameBytes(.command(command), senderKeyID: UUID().uuidString) < RelayPayloadLimits.maxWebSocketFrameBytes)
        #expect(ManageAgentChat(.send(id: UUID(), text: "message"), target: target).maximumEncodedBytes == AgentChatWire.maximumRequestBytes)
    }

    @Test
    func blockingAnswersCannotMasqueradeAsOrdinaryInput() {
        let request = AgentResponseRequest.permission(.init(title: "Edit", description: "A file"))
        #expect(AgentChatForm.accepts(.permission(decision: .deny, appliedSuggestionID: nil), for: request))
        #expect(!AgentChatForm.accepts(.prompt(text: "run something"), for: request))
        #expect(!AgentChatForm.accepts(.approvePlan(decision: .approve, editedPlan: nil), for: request))
    }
}

extension AgentChatProtocolTests {
    @Test
    func conditionalPageAndTimingAreAdditiveAndSeparateReadKeys() throws {
        let page = UUID()
        let old = ManageAgentChat(.snapshot(endingBefore: nil), target: target)
        let encoded = try JSONEncoder().encode(old)
        let decoded = try JSONDecoder().decode(ManageAgentChat.self, from: encoded)
        #expect(decoded.knownHistoryPage == nil && decoded.measureOpen == nil && decoded.version == 2)
        let conditional = ManageAgentChat(old.operation, target: target, observesHistory: true, knownHistoryPage: page, measureOpen: true)
        let roundTrip = try JSONDecoder().decode(ManageAgentChat.self, from: JSONEncoder().encode(conditional))
        #expect(roundTrip == conditional)
        let original = CommandMessage(paneId: "%1", command: old.commandType)
        let current = CommandMessage(paneId: "%1", command: conditional.commandType)
        #expect(current.conditionalReadKey != original.conditionalReadKey)
        let host = UUID()
        let instance = AgentWorkflowInstance(hostID: host, pluginID: target.pluginID, processID: 42, processRuntimeID: "one", workspacePane: target.workspacePane, paneID: "%1", conversationID: "native", displayName: "test", workingDirectory: "/work", capabilities: nil, readiness: .ready)
        var previous = AgentChatSnapshot(hostID: host, instance: instance)
        previous.historyPageID = page
        var update = previous
        update.historyUnchanged = true
        #expect(throws: AgentWorkflowError.self) { try update.restoreHistory(from: nil) }
        previous.historyPageID = UUID()
        #expect(throws: AgentWorkflowError.self) { try update.restoreHistory(from: previous) }
        #expect(AgentChatHostTiming.milliseconds(.seconds(1) + .milliseconds(125)) == 1_125)
    }
}

extension AgentChatProtocolTests {
    @Test
    func boundNavigationRetainsSourceAndRequiresAnExplicitCapability() throws {
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: "codex", processID: 42, processRuntimeID: "runtime", workspacePane: workspace, paneID: "%1", conversationID: "native", displayName: "test", workingDirectory: "/repo", capabilities: nil, readiness: .ready)
        let request = ManageAgentChat(.navigate(.up), target: .init(workspacePane: workspace, pluginID: "codex", conversationID: "native"), expectedHostID: instance.hostID, expectedInstance: instance)
        let decoded = try JSONDecoder().decode(ManageAgentChat.self, from: JSONEncoder().encode(request))
        #expect(decoded == request && decoded.operation.isMutation)
        var snapshot = AgentChatSnapshot(hostID: instance.hostID, instance: instance)
        #expect(try JSONDecoder().decode(AgentChatSnapshot.self, from: JSONEncoder().encode(snapshot)).canNavigate == nil)
        snapshot.canNavigate = true
        #expect(try JSONDecoder().decode(AgentChatSnapshot.self, from: JSONEncoder().encode(snapshot)).canNavigate == true)
    }
}

extension AgentChatProtocolTests {
    @Test(arguments: [AgentChatNavigationSelection.native(serverPID: 124, runtimeID: "native", conversationID: "A"), .native(serverPID: 124, runtimeID: "native", conversationID: nil), .writer("A"), .writer(""), .terminal])
    func navigationSelectionIsQuotedAndDistinguishesMissingEvidence(selection: AgentChatNavigationSelection) throws {
        let request = ManageAgentChat(.navigate(.up), target: target, expectedNavigationSelection: selection)
        let encoded = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(ManageAgentChat.self, from: encoded).expectedNavigationSelection == selection)
        var legacyRequest = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyRequest.removeValue(forKey: "expectedNavigationSelection")
        #expect(try JSONDecoder().decode(ManageAgentChat.self, from: JSONSerialization.data(withJSONObject: legacyRequest)).expectedNavigationSelection == nil)
        let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: target.pluginID, processID: 42, processRuntimeID: "runtime", workspacePane: target.workspacePane, paneID: "%1", conversationID: "", displayName: "test", workingDirectory: "/repo", capabilities: nil, readiness: .ready)
        var snapshot = AgentChatSnapshot(hostID: instance.hostID, instance: instance)
        snapshot.canNavigate = true
        snapshot.navigationSelection = selection
        let data = try JSONEncoder().encode(snapshot)
        #expect(try JSONDecoder().decode(AgentChatSnapshot.self, from: data).navigationSelection == selection)
        var legacySnapshot = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacySnapshot.removeValue(forKey: "navigationSelection")
        let legacy = try JSONDecoder().decode(AgentChatSnapshot.self, from: JSONSerialization.data(withJSONObject: legacySnapshot))
        #expect(legacy.canNavigate == true && legacy.navigationSelection == nil)
    }

    @Test
    func orbieNestedChatSharesMutationLimitsConditionalReadsAndForwardCapabilities() throws {
        let reference = AgentChatTextReference(messageID: UUID(), part: .answer, byteCount: 100, sha256: String(repeating: "c", count: 64))
        let read = ManageOrbieChat(.chat(conversationID: "orbie", .text(reference, offset: 0)), chatProtocol: AgentChatWire.version, historySource: .saved)
        let nativeRead = ManageOrbieChat(.chat(conversationID: "orbie", .text(reference, offset: 0)), chatProtocol: AgentChatWire.version, historySource: .native)
        let stage = ManageOrbieChat(.chat(conversationID: "orbie", .stageAttachments([.init(name: "a.bin", data: Data(repeating: 1, count: 4))])), chatProtocol: AgentChatWire.version)
        let send = ManageOrbieChat(.chat(conversationID: "orbie", .send(id: UUID(), text: "hi")), chatProtocol: AgentChatWire.version, supportsFollowUpParent: true, expectedParentMessageID: UUID())
        #expect(!read.operation.isMutation)
        #expect(stage.operation.isMutation && stage.maximumEncodedBytes == 768 * 1_024)
        #expect(send.operation.isMutation && send.maximumEncodedBytes == OrbieChatWire.maximumRequestBytes)
        #expect(WebSocketMessage.command(.init(id: UUID(), paneId: "", command: read.commandType)).trafficClass == .background)
        #expect(WebSocketMessage.command(.init(id: UUID(), paneId: "", command: send.commandType)).trafficClass == .interactive)

        let savedKey = CommandMessage(id: UUID(), paneId: "", command: read.commandType).conditionalReadKey
        let nativeKey = CommandMessage(id: UUID(), paneId: "", command: nativeRead.commandType).conditionalReadKey
        let sendKey = CommandMessage(id: UUID(), paneId: "", command: send.commandType).conditionalReadKey
        let receiptKey = CommandMessage(id: UUID(), paneId: "", command: ManageOrbieChat(.chat(conversationID: "orbie", .receipt(UUID())), chatProtocol: AgentChatWire.version).commandType).conditionalReadKey
        #expect(savedKey != nil && nativeKey != nil && savedKey != nativeKey)
        #expect(receiptKey != nil && sendKey == nil)

        var snapshot = OrbieChatSnapshot(hostID: UUID())
        snapshot.sharedChatVersion = AgentChatWire.version
        snapshot.capabilities = [.readOnlyHistory, .init(rawValue: "futureCapability")]
        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(OrbieChatSnapshot.self, from: encoded)
        #expect(decoded.supports(.readOnlyHistory))
        #expect(!decoded.supports(.writeControls))
        #expect(decoded.capabilities?.contains(.init(rawValue: "futureCapability")) == true)
        var legacyJSON = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        for key in ["sharedChatVersion", "capabilities", "historySource", "chat", "textReferences", "historyIssue", "initialDraft", "fixedInitialMessageID"] {
            legacyJSON.removeValue(forKey: key)
        }
        let legacy = try JSONDecoder().decode(OrbieChatSnapshot.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        #expect(legacy.sharedChatVersion == nil && !legacy.supports(.readOnlyHistory))
    }
}

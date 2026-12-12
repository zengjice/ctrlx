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

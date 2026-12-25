import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import PiPluginCore

struct PiWorkflowTranscriptTests {
    private let conversation = UUID().uuidString
    private func line(_ text: String) -> Data {
        Data(text.utf8)
    }

    private func started(candidate: String = "") throws -> PiWorkflowTranscript {
        var parser = PiWorkflowTranscript(conversationID: conversation, nativeTurnID: "user1", candidate: candidate)
        _ = try parser.consume(line("{\"type\":\"session\",\"version\":3,\"id\":\"\(conversation)\"}"))
        _ = try parser.consume(line(#"{"type":"message","id":"user1","parentId":null,"message":{"role":"user","content":"Task"}}"#))
        return parser
    }

    @Test
    func assistantCompletionWaitsForNativeSettlingAndMatchesTheStop() throws {
        var parser = try started(candidate: "Final")
        #expect(try parser.consume(line(#"{"type":"message","id":"a1","parentId":"user1","message":{"role":"assistant","stopReason":"stop","content":[{"type":"text","text":"Final"}]}}"#)) == nil)
        #expect(parser.recoveredCompletion == nil)
        #expect(try parser.consume(line(#"{"type":"custom","customType":"ctrlx.turn_end","id":"end1","parentId":"a1","data":{"nativeTurnID":"user1","outcome":"succeeded","text":"Final"}}"#)) == .succeeded("Final"))
        #expect(parser.updateCandidate("New Stop not persisted") == nil)
        #expect(parser.recoveredCompletion == nil)
        #expect(parser.updateCandidate("Final") == .succeeded("Final"))
    }

    @Test(arguments: ["failed", "succeeded"])
    func aDifferentTurnOrBranchCannotCompleteThisInput(outcome: String) throws {
        var parser = try started()
        _ = try parser.consume(line("{\"type\":\"custom\",\"customType\":\"ctrlx.turn_end\",\"id\":\"other\",\"parentId\":\"unrelated\",\"data\":{\"nativeTurnID\":\"user1\",\"outcome\":\"\(outcome)\",\"text\":\"Old answer\"}}"))
        #expect(parser.recoveredCompletion == nil)
        _ = try parser.consume(line("{\"type\":\"custom\",\"customType\":\"ctrlx.turn_end\",\"id\":\"other2\",\"parentId\":\"user1\",\"data\":{\"nativeTurnID\":\"oldUser\",\"outcome\":\"\(outcome)\",\"text\":\"Old answer\"}}"))
        #expect(parser.recoveredCompletion == nil)
    }

    @Test
    func interruptionIsDurableAndLaterWorkInvalidatesAnEarlierAnswer() throws {
        var parser = try started()
        _ = try parser.consume(line(#"{"type":"message","id":"a1","parentId":"user1","message":{"role":"assistant","stopReason":"stop","content":[{"type":"text","text":"Proposal"}]}}"#))
        _ = try parser.consume(line(#"{"type":"custom","customType":"ctrlx.turn_end","id":"end1","parentId":"a1","data":{"nativeTurnID":"user1","outcome":"succeeded","text":"Proposal"}}"#))
        #expect(parser.recoveredCompletion == .succeeded("Proposal"))
        _ = try parser.consume(line(#"{"type":"message","id":"a2","parentId":"end1","message":{"role":"assistant","content":[]}}"#))
        #expect(parser.recoveredCompletion == nil)
        _ = try parser.consume(line(#"{"type":"custom","customType":"ctrlx.turn_end","id":"end2","parentId":"a2","data":{"nativeTurnID":"user1","outcome":"failed","text":"Interrupted"}}"#))
        #expect(parser.recoveredCompletion == .failed("Interrupted"))
    }

    @Test(arguments: ["toolUse", "aborted", "error", "stop"])
    func aSettledMarkerCannotReplaceNativeAssistantEvidence(stopReason: String) throws {
        var parser = try started()
        _ = try parser.consume(line("{\"type\":\"message\",\"id\":\"a1\",\"parentId\":\"user1\",\"message\":{\"role\":\"assistant\",\"stopReason\":\"\(stopReason)\",\"content\":[{\"type\":\"text\",\"text\":\"Different answer\"}]}}"))
        _ = try parser.consume(line(#"{"type":"custom","customType":"ctrlx.turn_end","id":"end1","parentId":"a1","data":{"nativeTurnID":"user1","outcome":"succeeded","text":"Wrong answer"}}"#))
        #expect(parser.recoveredCompletion == nil)
    }

    @Test
    func inputAndToolActivityExcludeReasoningAndToolResults() throws {
        var parser = try started()
        #expect(try parser.submittedTurnID(in: line(#"{"type":"message","id":"tool","message":{"role":"toolResult","content":"secret result"}}"#)) == nil)
        #expect(try parser.submittedInput(in: line(#"{"type":"message","id":"input","message":{"role":"user","content":[{"type":"image"},{"type":"text","text":"Check image"}]}}"#)) == "[Image #1]Check image")
        parser.captureActivity(aligningWith: [])
        _ = try parser.consume(line(#"{"type":"message","id":"a1","parentId":"user1","message":{"role":"assistant","content":[{"type":"thinking","text":"private"},{"type":"toolCall","id":"call1","name":"bash"}]}}"#))
        #expect(parser.activity.map(\.text) == ["bash"])
        #expect(parser.activity.first?.kind == .command)
        #expect(parser.recordedExecutionActivity)
        _ = try parser.consume(line(#"{"type":"custom","id":"custom","parentId":"a1","customType":"another-extension","data":[1,2,3]}"#))

        // R2: Pi search tool calls (`grep`, `find`, `ls`) map to display `.search` AND record execution evidence,
        // while pure assistant text leaves `recordedExecutionActivity == false`.
        var textOnly = try started()
        textOnly.captureActivity(aligningWith: [])
        _ = try textOnly.consume(line(#"{"type":"message","id":"a1","parentId":"user1","message":{"role":"assistant","content":[{"type":"text","text":"Working on it"}]}}"#))
        #expect(!textOnly.recordedExecutionActivity)

        for tool in ["grep", "find", "ls"] {
            var searchParser = try started()
            searchParser.captureActivity(aligningWith: [])
            _ = try searchParser.consume(line(#"{"type":"message","id":"a1","parentId":"user1","message":{"role":"assistant","content":[{"type":"toolCall","id":"c1","name":"\#(tool)"}]}}"#))
            #expect(searchParser.recordedActivityKinds.contains(.search))
            #expect(searchParser.recordedExecutionActivity)
        }
    }

    @Test
    func modelCatalogAndFooterKeepProviderIdentity() throws {
        let models = try PiPluginCore.parseModels(#"{"type":"response","id":"ctrlx-models","command":"get_available_models","success":true,"data":{"models":[{"provider":"openai","id":"shared-model","reasoning":true,"thinkingLevelMap":{"minimal":null,"xhigh":"xhigh"}},{"provider":"other","id":"shared-model","reasoning":false}]}}"#)
        #expect(models.map(\.id) == ["openai/shared-model", "other/shared-model"])
        let core = PiPluginCore(sidecar: EchoPluginCore())
        #expect(models[0].efforts == ["off", "low", "medium", "high", "xhigh"])
        #expect(core.modelSelection(lines: ["1%/200k (auto) (openai) shared-model • high"], models: models) == .init(model: "openai/shared-model", effort: "high"))
        #expect(core.modelSelection(lines: ["1%/200k (auto) shared-model • high"], models: models) == nil)
        #expect(core.modelSelection(lines: ["(openai) shared-model • high"], models: models) == nil)
        #expect(core.supportsWorkflowCLI("1.7.0"))
        #expect(!core.supportsWorkflowCLI("0.80.3"))
        #expect(!core.supportsWorkflowCLI("1.8.0"))
    }
}

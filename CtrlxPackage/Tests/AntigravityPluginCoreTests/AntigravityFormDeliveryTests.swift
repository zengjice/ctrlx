import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import AntigravityPluginCore

private actor FormHost: PluginHost {
    let lines: [String]
    var batches: [[PluginTmuxKey]] = []
    init(_ lines: [String]) {
        self.lines = lines
    }

    func terminalSnapshot(paneID: String) -> [String]? {
        lines
    }

    func sendKeys(sessionID: String, _ keys: [PluginTmuxKey]) {
        batches.append(keys)
    }

    func setProjects(_: [AgentProject]) { }
    func emit(_: PluginEvent) { }
    func sendText(sessionID: String, _: String) { }
    func log(_: LogLine) { }
}

private extension AntigravityPluginCore {
    func seed(_ form: AntigravityNativeForm, host: any PluginHost) {
        self.host = host
        nativeForms["%1"] = form
    }
}

struct AntigravityFormDeliveryTests {
    @Test
    func concurrentViewerAnswersCannotSubmitTheQuestionTwice() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let questions = try #require(AntigravityPluginCore.questions([["question": "Which?", "options": ["One", "Two"]]]))
        let host = FormHost(["> Old task", "Question", "Question 1/1: Which?", "> 1. One", " 2. Two", "↑/↓ Navigate · esc Skip"])
        await core.seed(.init(requestID: "request", conversationID: "conversation", sequence: 1, callID: "call", nativeTool: "ask_question", permission: false, questions: questions), host: host)
        let answer = AgentResponse.askUserQuestion(answers: [.init(questionID: "q0", selectedOptionIDs: ["q0-o1"])])
        async let first: Void = core.deliverResponse(sessionID: "%1", requestID: "request", answer)
        async let second: Void = core.deliverResponse(sessionID: "%1", requestID: "request", answer)
        _ = await (first, second)
        #expect(await host.batches.count == 1)
        #expect(await host.batches.first?.first == .down)
        await core.shutdown()
    }

    @Test
    func mixedMultipleChoiceAndCustomTextUseTheNativeWriteInOption() throws {
        let request = try #require(AntigravityPluginCore.questions([["question": "Which?", "options": ["One", "Two"], "is_multi_select": true]]))
        let question = try #require(request.questions.first)
        #expect(AntigravityPluginCore.answerKeys(.init(questionID: "q0", selectedOptionIDs: ["q0-o0"], freeText: "Custom"), question: question) == [.space, .down, .down, .enter, .text("Custom"), .enter])
    }
}

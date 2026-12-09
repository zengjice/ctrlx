import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import AntigravityPluginCore

private actor FormTranslationSidecar: PluginCore {
    let arrivals: AsyncStream<UInt64>.Continuation
    var pending: [UInt64: CheckedContinuation<PluginEvent?, Never>] = [:]

    init(_ arrivals: AsyncStream<UInt64>.Continuation) {
        self.arrivals = arrivals
    }

    func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
        let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
        guard payload?["hookEventName"] as? String == "PreToolUse", let sequence = payload?["sourceSequence"] as? UInt64 else {
            return .init(pluginID: "antigravity", sessionID: "conversation", state: .working)
        }
        return await withCheckedContinuation { continuation in
            pending[sequence] = continuation
            arrivals.yield(sequence)
        }
    }

    func release(_ sequence: UInt64) {
        pending.removeValue(forKey: sequence)?.resume(returning: .init(
            pluginID: "antigravity", sessionID: "conversation", state: .working,
            notification: .init(title: "Question", body: "Which?", isQuestion: true, questionID: "conversation:step-0:call-\(sequence)", kind: .question),
            tmuxPane: "%1", sourceSequence: sequence
        ))
    }

    func initialize(_: PluginEnv, host _: any PluginHost) { }
    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
    func refreshProjects() { }
    func commandForLaunch(projectPath _: String) -> LaunchCommand? {
        nil
    }

    func install(configRoot _: String?) -> InstallResult {
        .alreadyInstalled
    }

    func uninstall(configRoot _: String?) { }
    func installStatus(configRoot _: String?) -> PluginInstallStatus {
        .notInstalled
    }

    func applySettings(_: Data) -> SettingsResult {
        .applied
    }

    func shutdown() { }
}

private actor FormIngressHost: PluginHost {
    var lines: [String]?
    var events: [PluginEvent] = []

    init(_ lines: [String]?) {
        self.lines = lines
    }

    func setLines(_ lines: [String]) {
        self.lines = lines
    }

    func terminalSnapshot(paneID _: String) -> [String]? {
        lines
    }

    func emit(_ event: PluginEvent) {
        events.append(event)
    }

    func setProjects(_: [AgentProject]) { }
    func sendKeys(sessionID _: String, _: [PluginTmuxKey]) { }
    func sendText(sessionID _: String, _: String) { }
    func log(_: LogLine) { }
}

private extension AntigravityPluginCore {
    func setFormIngressHost(_ host: any PluginHost) {
        self.host = host
    }

    func pendingFormTask() -> Task<Void, Never>? {
        formTasks["%1"]
    }

    func pendingFormRequest() -> String? {
        nativeForms["%1"]?.requestID
    }
}

enum NativeFormIngressKind: CaseIterable, Sendable {
    case question
    case permission
    case fileEdit
    case fallback

    var lines: [String]? {
        switch self {
        case .question: ["Question", "Question 1/1: Which?", "> 1. One", " 2. Two", "↑/↓ Navigate · esc Skip"]
        case .permission: ["Run this command?", "> 1. Yes, run command", " 2. Allow conversation", " 3. Always allow", " 4. No, cancel"]
        case .fileEdit: ["Pending edit", "──────────", "fixture.txt  +1 -1", "  1  -  before", "  1  +  after", "Accept this file edit?", "> 1. Yes, accept this change", "  2. No, reject this change", "↑/↓ Navigate · f full diff"]
        case .fallback: nil
        }
    }
}

struct AntigravityFormIngressTests {
    private func frame(_ event: String, sequence: UInt64, permission: Bool = false, nativeTool: String? = nil) throws -> IngressFrame {
        try .init(pluginID: "antigravity", context: ["TMUX_PANE": "%1"], payload: JSONSerialization.data(withJSONObject: [
            "hookEventName": event, "sourceSequence": sequence, "conversationId": "conversation", "nativeTurnID": "step-0",
            "toolCall": ["id": "call-\(sequence)", "name": nativeTool ?? (permission ? "run_command" : "ask_question"), "args": ["questions": [["question": "Which?", "options": ["One", "Two"]]]]],
        ]))
    }

    @Test(.timeLimit(.minutes(1)), arguments: NativeFormIngressKind.allCases, ["current", "cancelled", "replaced"])
    func translationRetainsOnlyTheCurrentForm(kind: NativeFormIngressKind, scenario: String) async throws {
        let arrivals = AsyncStream<UInt64>.makeStream()
        defer { arrivals.continuation.finish() }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let host = FormIngressHost(kind.lines)
        await core.setFormIngressHost(host)
        var waiting = arrivals.stream.makeAsyncIterator()
        #expect(try await core.deferIngress(frame("PreToolUse", sequence: 10, permission: kind == .permission, nativeTool: kind == .fileEdit ? "edit_file" : nil), emit: { await host.emit($0) }))
        let firstTask = try #require(await core.pendingFormTask())
        #expect(await waiting.next() == 10)

        var replacementTask: Task<Void, Never>?
        if scenario == "cancelled" {
            let next = try frame("PreInvocation", sequence: 20)
            #expect(await core.deferIngress(next, emit: { await host.emit($0) }) == false)
            try await host.emit(#require(await core.handleIngress(next)))
        } else if scenario == "replaced" {
            try await host.setLines(#require(NativeFormIngressKind.question.lines))
            #expect(try await core.deferIngress(frame("PreToolUse", sequence: 30), emit: { await host.emit($0) }))
            replacementTask = try #require(await core.pendingFormTask())
            #expect(await waiting.next() == 30)
        }

        await sidecar.release(10)
        await firstTask.value
        if scenario == "cancelled" {
            #expect(await host.events.map(\.state) == [.working])
            #expect(await host.events.first?.notification == nil)
            #expect(await core.pendingFormRequest() == nil)
            #expect(await core.pendingFormTask() == nil)
        } else if scenario == "replaced" {
            #expect(await host.events.isEmpty)
            #expect(await core.pendingFormRequest() == "conversation:step-0:call-30")
            #expect(await core.pendingFormTask() != nil)
            await sidecar.release(30)
            await replacementTask?.value
            let events = await host.events
            #expect(events.count == 1)
            #expect(events.last?.sourceSequence == 30)
            #expect(await core.pendingFormRequest() == "conversation:step-0:call-30")
        } else {
            let events = await host.events
            #expect(events.count == 1)
            #expect(events.first?.sourceSequence == 10)
            if kind == .fallback {
                #expect(events.first?.notification?.questionID == "conversation:step-0:call-10")
                #expect(await core.pendingFormRequest() == nil)
            } else {
                switch events.first?.state {
                case let .awaitingReplies(_, requestID),
                     let .awaitingPermission(_, requestID):
                    #expect(requestID == "conversation:step-0:call-10")
                default: Issue.record("The current native form must be published")
                }
                #expect(await core.pendingFormRequest() == "conversation:step-0:call-10")
            }
        }
        #expect(await core.pendingFormTask() == nil)
        await core.shutdown()
    }
}

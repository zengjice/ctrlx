import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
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
    var origin: PluginEventOrigin?
    var panes: [String]?
    var snapshotCount = 0
    var settled = false
    var permissionKeys: [[PluginTmuxKey]] = []

    init(_ lines: [String]?) {
        self.lines = lines
    }

    func setLines(_ lines: [String]) {
        self.lines = lines
    }

    func setOrigin(_ origin: PluginEventOrigin?) {
        self.origin = origin
    }

    func setPanes(_ panes: [String]?) {
        self.panes = panes
    }

    func setSettled() {
        settled = true
    }

    func eventOrigin(paneID _: String) -> PluginEventOrigin? {
        origin
    }

    func agentPanesIfAvailable() -> [String]? {
        panes
    }

    func processInvocation(matching origin: PluginEventOrigin) -> AgentResumeInvocation? {
        .init(executable: "/fixture/agy", arguments: ["--conversation", origin.conversationID])
    }

    func terminalSnapshot(paneID _: String) -> [String]? {
        snapshotCount += 1
        return lines
    }

    func emit(_ event: PluginEvent) {
        events.append(event)
    }

    func setProjects(_: [AgentProject]) { }
    func sendKeys(sessionID _: String, _: [PluginTmuxKey]) { }
    func sendPermissionKeys(sessionID _: String, _ keys: [PluginTmuxKey]) -> Bool {
        permissionKeys.append(keys)
        return true
    }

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
    private func frame(_ event: String, sequence: UInt64, permission: Bool = false, nativeTool: String? = nil, callID: String? = nil, nativeContext: Bool = false) throws -> IngressFrame {
        var payload: [String: Any] = [
            "hookEventName": event, "sourceSequence": sequence, "conversationId": nativeContext ? AntigravityNativePermissionFixtures.conversationID : "conversation", "nativeTurnID": "step-0",
            "toolCall": ["id": callID ?? "call-\(sequence)", "name": nativeTool ?? (permission ? "run_command" : "ask_question"), "args": ["questions": [["question": "Which?", "options": ["One", "Two"]]]]],
        ]
        if nativeContext {
            payload["artifactDirectoryPath"] = "/private/fixture/brain/\(AntigravityNativePermissionFixtures.conversationID)"
            payload["stepIdx"] = 2
        }
        return try .init(pluginID: "antigravity", context: ["TMUX_PANE": "%1"], payload: JSONSerialization.data(withJSONObject: payload))
    }

    private func waitForSnapshot(_ host: FormIngressHost) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await host.snapshotCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await host.snapshotCount > 0)
    }

    private func waitForEvents(_ host: FormIngressHost) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await host.events.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await host.events.isEmpty == false)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["inconclusive", "reviewed", "wrappedReview", "agy16WrappedReview", "agy16FullCommand", "explicitAsk", "forceAsk", "hookAsk", "otherCommand"], [false, true])
    func nativeRecordFlowsThroughTheFormAndAllowOnce(scenario: String, yolo: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-form-chain-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try frame("PreToolUse", sequence: 10, permission: true, callID: AntigravityNativePermissionFixtures.callID, nativeContext: true)
        var payload = try #require(JSONSerialization.jsonObject(with: original.payload) as? [String: Any])
        payload["artifactDirectoryPath"] = root.appendingPathComponent("brain/\(AntigravityNativePermissionFixtures.conversationID)").path
        let context = try #require(AntigravityNativePermissionContext(payload: payload, callID: AntigravityNativePermissionFixtures.callID))
        try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoded: String = switch scenario {
        case "explicitAsk": AntigravityNativePermissionFixtures.explicitAsk
        case "forceAsk": AntigravityNativePermissionFixtures.forceAsk
        case "hookAsk": AntigravityNativePermissionFixtures.hookAsk
        case "reviewed",
             "wrappedReview",
             "agy16WrappedReview",
             "agy16FullCommand": AntigravityNativePermissionFixtures.reviewed
        default: AntigravityNativePermissionFixtures.inconclusive
        }
        let bytes = try #require(Data(base64Encoded: encoded))
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        var connection: OpaquePointer?
        #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
        let database = try #require(connection)
        defer { sqlite3_close(database) }
        #expect(sqlite3_exec(database, "CREATE TABLE steps(idx,step_type,status,step_format,step_payload); INSERT INTO steps VALUES(2,132,9,0,X'\(hex)')", nil, nil, nil) == SQLITE_OK)

        let arrivals = AsyncStream<UInt64>.makeStream()
        let published = AsyncStream<PluginEvent>.makeStream()
        defer { arrivals.continuation.finish()
            published.continuation.finish()
        }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let lines: [String] = switch scenario {
        case "agy16WrappedReview": AntigravityNativePermissionFixtures.agy16WrappedReviewedLines
        case "agy16FullCommand": AntigravityNativePermissionFixtures.agy16FullCommandLines
        case "wrappedReview": AntigravityNativePermissionFixtures.wrappedReviewedLines
        case "reviewed": AntigravityNativePermissionFixtures.reviewedLines
        default: AntigravityNativePermissionFixtures.lines
        }
        let host = FormIngressHost(lines.map {
            scenario == "otherCommand" && $0 == "  " + AntigravityNativePermissionFixtures.command ? "  printf another-command" : $0
        })
        await core.setFormIngressHost(host)
        try await withDependencies {
            $0[AntigravityNativePermissionClient.self] = .liveValue
        } operation: {
            let nativeFrame = try IngressFrame(pluginID: "antigravity", context: original.context, payload: JSONSerialization.data(withJSONObject: payload))
            let handled = await core.deferIngress(nativeFrame, emit: { event in
                await host.emit(event)
                if yolo, case let .awaitingPermission(permission, requestID) = event.state, permission.isAutoApprovable {
                    #expect(await core.autoApprovePermission(sessionID: "%1", requestID: requestID))
                    #expect(await core.autoApprovePermission(sessionID: "%1", requestID: requestID) == false)
                }
                published.continuation.yield(event)
            })
            #expect(handled)
            let task = try #require(await core.pendingFormTask())
            var arrival = arrivals.stream.makeAsyncIterator()
            #expect(await arrival.next() == 10)
            await sidecar.release(10)
            var publication = published.stream.makeAsyncIterator()
            let event = try #require(await publication.next())
            guard case let .awaitingPermission(permission, _) = event.state else {
                Issue.record("Native permission must reach the Host policy check")
                await core.shutdown()
                return
            }
            let eligible = ["inconclusive", "reviewed", "wrappedReview", "agy16WrappedReview", "agy16FullCommand"].contains(scenario)
            #expect(permission.isAutoApprovable == eligible)
            #expect(await host.permissionKeys == (yolo && eligible ? [[.enter]] : []))
            await core.shutdown()
            await task.value
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func nativeSettlementRetiresDetectionWithoutTheCompletionHook(published: Bool) async throws {
        let arrivals = AsyncStream<UInt64>.makeStream()
        defer { arrivals.continuation.finish() }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let host = FormIngressHost(published ? NativeFormIngressKind.permission.lines : nil)
        await core.setFormIngressHost(host)
        try await withDependencies {
            $0[AntigravityNativePermissionClient.self].isSettled = { _ in await host.settled }
        } operation: {
            #expect(try await core.deferIngress(frame("PreToolUse", sequence: 10, permission: true, nativeContext: true), emit: { await host.emit($0) }))
            let task = try #require(await core.pendingFormTask())
            try await waitForSnapshot(host)
            if published {
                var iterator = arrivals.stream.makeAsyncIterator()
                #expect(await iterator.next() == 10)
                await sidecar.release(10)
                try await waitForEvents(host)
            }
            await host.setSettled()
            await task.value
            #expect(await core.pendingFormTask() == nil)
            #expect(await core.pendingFormRequest() == nil)
        }
        await core.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelledToolRestoresIdleWithoutCompletionHooks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cancelled-form-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try frame("PreToolUse", sequence: 10, permission: true, callID: AntigravityNativePermissionFixtures.callID, nativeContext: true)
        var payload = try #require(JSONSerialization.jsonObject(with: original.payload) as? [String: Any])
        payload["artifactDirectoryPath"] = root.appendingPathComponent("brain/\(AntigravityNativePermissionFixtures.conversationID)").path
        let context = try #require(AntigravityNativePermissionContext(payload: payload, callID: AntigravityNativePermissionFixtures.callID))
        try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)
        var bytes = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.inconclusive))
        let pendingHex = bytes.map { String(format: "%02x", $0) }.joined()
        var connection: OpaquePointer?
        #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
        let database = try #require(connection)
        defer { sqlite3_close(database) }
        #expect(sqlite3_exec(database, "CREATE TABLE steps(idx,step_type,status,step_format,step_payload); INSERT INTO steps VALUES(2,132,9,0,X'\(pendingHex)')", nil, nil, nil) == SQLITE_OK)

        let arrivals = AsyncStream<UInt64>.makeStream()
        defer { arrivals.continuation.finish() }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let host = FormIngressHost(["⎿  Interrupted · What should Antigravity CLI do instead?", ">", "? for shortcuts"])
        await host.setOrigin(.init(pluginID: "antigravity", paneID: "%1", workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()), conversationID: context.conversationID, processID: "123", runtimeID: "same-runtime"))
        await host.setPanes(["%1"])
        await core.setFormIngressHost(host)
        try await withDependencies {
            $0[AntigravityNativePermissionClient.self] = .liveValue
            $0[AntigravityNativeStateClient.self].idleRevision = { _, _ in "0:3:fixture-idle" }
        } operation: {
            let nativeFrame = try IngressFrame(pluginID: "antigravity", context: original.context, payload: JSONSerialization.data(withJSONObject: payload))
            #expect(await core.deferIngress(nativeFrame, emit: { await host.emit($0) }))
            let task = try #require(await core.pendingFormTask())
            try await waitForSnapshot(host)
            await core.startNativeStateObservation()
            try await Task.sleep(for: .milliseconds(600))
            #expect(await core.pendingFormRequest() != nil)
            #expect(await host.events.isEmpty)

            let statusRange = try #require(bytes.range(of: Data([32, 9])))
            bytes.replaceSubrange(statusRange, with: [32, 6])
            let cancelledHex = bytes.map { String(format: "%02x", $0) }.joined()
            #expect(sqlite3_exec(database, "UPDATE steps SET status=6,step_payload=X'\(cancelledHex)' WHERE idx=2", nil, nil, nil) == SQLITE_OK)
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while await host.events.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let events = await host.events
            #expect(events.count == 1)
            #expect(events.first?.state == .idle)
            #expect(events.first?.nativeStateRevision == 0)
            #expect(events.first?.workflow == nil)
            #expect(await core.pendingFormRequest() == nil)
            #expect(await core.pendingFormTask() == nil)
            #expect(await sidecar.pending.isEmpty)
            #expect(await host.permissionKeys.isEmpty)
            await core.shutdown()
            await task.value
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func permissionDetectionSurvivesTheOldTimeout() async throws {
        let arrivals = AsyncStream<UInt64>.makeStream()
        defer { arrivals.continuation.finish() }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let host = FormIngressHost(nil)
        await core.setFormIngressHost(host)
        #expect(try await core.deferIngress(frame("PreToolUse", sequence: 10, permission: true), emit: { await host.emit($0) }))
        let task = try #require(await core.pendingFormTask())
        try await waitForSnapshot(host)
        try await Task.sleep(for: .seconds(16))
        #expect(await sidecar.pending.isEmpty)
        #expect(await host.events.isEmpty)
        #expect(await core.pendingFormRequest() == "conversation:step-0:call-10")
        try await host.setLines(#require(NativeFormIngressKind.permission.lines))
        var iterator = arrivals.stream.makeAsyncIterator()
        #expect(await iterator.next() == 10)
        await sidecar.release(10)
        try await waitForEvents(host)
        guard case let .awaitingPermission(_, requestID) = await host.events.last?.state else {
            Issue.record("A late native permission must still be published")
            await core.shutdown()
            return
        }
        #expect(requestID == "conversation:step-0:call-10")
        await core.shutdown()
        await task.value
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["PostToolUse", "PreInvocation", "SessionStart", "Stop", "shutdown", "replacement", "exit"])
    func pendingPermissionDetectionEndsWithItsOwner(scenario: String) async throws {
        let arrivals = AsyncStream<UInt64>.makeStream()
        defer { arrivals.continuation.finish() }
        let core = AntigravityPluginCore(sidecar: FormTranslationSidecar(arrivals.continuation))
        let host = FormIngressHost(nil)
        let pane = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        func origin(_ runtime: String) -> PluginEventOrigin {
            .init(pluginID: "antigravity", paneID: "%1", workspacePane: pane, conversationID: "conversation", processID: "1", runtimeID: runtime)
        }
        await host.setOrigin(origin("original"))
        await core.setFormIngressHost(host)
        #expect(try await core.deferIngress(frame("PreToolUse", sequence: 10, permission: true), emit: { await host.emit($0) }))
        let task = try #require(await core.pendingFormTask())
        try await waitForSnapshot(host)
        switch scenario {
        case "shutdown": await core.shutdown()
        case "replacement": await host.setOrigin(origin("replacement"))
        case "exit":
            await host.setOrigin(nil)
            await host.setPanes([])
        default:
            _ = try await core.deferIngress(frame(scenario, sequence: 20, permission: true, callID: "call-10"), emit: { await host.emit($0) })
        }
        await task.value
        #expect(await core.pendingFormTask() == nil)
        #expect(await core.pendingFormRequest() == nil)
        #expect(await host.events.allSatisfy { $0.state?.openForm == nil })
        await core.shutdown()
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
        if scenario == "current", kind == .permission || kind == .fileEdit {
            try await waitForEvents(host)
        } else {
            await firstTask.value
        }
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
        let shouldRemain = scenario == "current" && (kind == .permission || kind == .fileEdit)
        #expect(await (core.pendingFormTask() != nil) == shouldRemain)
        await core.shutdown()
        await firstTask.value
    }
}

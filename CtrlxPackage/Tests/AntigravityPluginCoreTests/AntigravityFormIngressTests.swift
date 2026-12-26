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
    var manualKeys: [[PluginTmuxKey]] = []
    var emittedOrigins: [PluginEventOrigin?] = []
    var onSnapshot: (@Sendable (Int) async -> Void)?

    init(_ lines: [String]?) {
        self.lines = lines
    }

    func setLines(_ lines: [String]?) {
        self.lines = lines
    }

    func setOnSnapshot(_ hook: (@Sendable (Int) async -> Void)?) {
        onSnapshot = hook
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

    func terminalSnapshot(paneID _: String) async -> [String]? {
        snapshotCount += 1
        let count = snapshotCount
        let hook = onSnapshot
        await hook?(count)
        return lines
    }

    func emit(_ event: PluginEvent) {
        events.append(event)
    }

    func emit(_ event: PluginEvent, origin: PluginEventOrigin?) {
        emittedOrigins.append(origin)
        events.append(event)
    }

    func setProjects(_: [AgentProject]) { }
    func sendKeys(sessionID _: String, _: [PluginTmuxKey]) { }
    func sendNativeFormKeys(sessionID _: String, _ keys: [PluginTmuxKey]) -> PluginKeyDeliveryResult {
        manualKeys.append(keys)
        return .delivered
    }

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

    @Test("Follow-up 56+147 confirmation on the same call publishes an independent manual approval form and isolates stale responses", .timeLimit(.minutes(1)), arguments: [true, false], [false, true])
    func followUpConfirmationPublishesIndependentManualForm(firstYolo: Bool, delayedRedraw: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-followup-form-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try frame("PreToolUse", sequence: 10, permission: true, callID: AntigravityNativePermissionFixtures.callID, nativeContext: true)
        var payload = try #require(JSONSerialization.jsonObject(with: original.payload) as? [String: Any])
        payload["artifactDirectoryPath"] = root.appendingPathComponent("brain/\(AntigravityNativePermissionFixtures.conversationID)").path
        let context = try #require(AntigravityNativePermissionContext(payload: payload, callID: AntigravityNativePermissionFixtures.callID))
        try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)

        let firstPending = try #require(AntigravityNativePermissionFixtures.liveRequestedInteraction(from: AntigravityNativePermissionFixtures.reviewed))
        let legacyAnswered = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.answered))
        let answeredEntry = try #require(AntigravityNativeFields(legacyAnswered)?.single(147))
        let completedField147 = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 147, payload: answeredEntry)
        let secondPending = try #require(AntigravityNativePermissionFixtures.liveRequestedCommandInteraction(
            from: AntigravityNativePermissionFixtures.reviewed,
            command: "git -C /private/fixture/SwiftTerm push fork main --force",
            reason: "Second confirmation requires manual approval."
        )) + completedField147
        let finalSettled = legacyAnswered + completedField147

        var connection: OpaquePointer?
        #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
        let database = try #require(connection)
        defer { sqlite3_close(database) }
        let firstHex = firstPending.map { String(format: "%02x", $0) }.joined()
        #expect(sqlite3_exec(database, "CREATE TABLE steps(idx,step_type,status,step_format,step_payload); INSERT INTO steps VALUES(2,132,9,0,X'\(firstHex)')", nil, nil, nil) == SQLITE_OK)

        let arrivals = AsyncStream<UInt64>.makeStream()
        let published = AsyncStream<PluginEvent>.makeStream()
        defer {
            arrivals.continuation.finish()
            published.continuation.finish()
        }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let firstLines = AntigravityNativePermissionFixtures.agy16WrappedReviewedLines
        let secondLines = [
            "Reason: Second confirmation requires manual approval.",
            "Requesting permission for:",
            "   git -C /private/fixture/SwiftTerm push fork main --force",
            "Run this command?",
            "> 1. Yes, run command",
            "2. Allow conversation",
            "3. Always allow",
            "4. No, cancel",
            "↑/↓ Navigate",
        ]
        let host = FormIngressHost(firstLines)
        let origin = PluginEventOrigin(
            pluginID: "antigravity",
            paneID: "%1",
            workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            conversationID: context.conversationID,
            processID: "123",
            runtimeID: "agy-runtime"
        )
        await host.setOrigin(origin)
        await host.setPanes(["%1"])
        await core.setFormIngressHost(host)

        try await withDependencies {
            $0[AntigravityNativePermissionClient.self] = .liveValue
        } operation: {
            let nativeFrame = try IngressFrame(pluginID: "antigravity", context: original.context, payload: JSONSerialization.data(withJSONObject: payload))
            let handled = await core.deferIngress(nativeFrame, emit: { event in
                await host.emit(event)
                if firstYolo, case let .awaitingPermission(permission, requestID) = event.state, permission.isAutoApprovable {
                    #expect(await core.autoApprovePermission(sessionID: "%1", requestID: requestID))
                }
                published.continuation.yield(event)
            })
            #expect(handled)
            let task = try #require(await core.pendingFormTask())
            var arrival = arrivals.stream.makeAsyncIterator()
            #expect(await arrival.next() == 10)
            await sidecar.release(10)
            var publication = published.stream.makeAsyncIterator()
            let firstEvent = try #require(await publication.next())
            guard case let .awaitingPermission(firstPermission, firstRequestID) = firstEvent.state else {
                Issue.record("Expected initial awaitingPermission event")
                await core.shutdown()
                return
            }
            let baseRequestID = "\(context.conversationID):step-0:\(AntigravityNativePermissionFixtures.callID)"
            #expect(firstRequestID == baseRequestID)
            #expect(firstPermission.isAutoApprovable)

            if firstYolo {
                #expect(await host.permissionKeys == [[.enter]])
            } else {
                try await core.deliverVerifiedResponse(sessionID: "%1", requestID: firstRequestID, .permission(decision: .allow, appliedSuggestionID: nil))
                #expect(await host.manualKeys == [[.enter]])
            }

            // Transition the same step to a second confirmation (field 56 + answered field 147).
            let secondHex = secondPending.map { String(format: "%02x", $0) }.joined()
            #expect(sqlite3_exec(database, "UPDATE steps SET step_payload=X'\(secondHex)' WHERE idx=2", nil, nil, nil) == SQLITE_OK)
            if delayedRedraw {
                // Keep Prompt #1's terminal text briefly; watcher must not publish Prompt #1's stale signature as Prompt #2.
                try await Task.sleep(for: .milliseconds(150))
                #expect(await host.events.count == 1)
            }
            await host.setLines(secondLines)

            let secondDeadline = ContinuousClock.now.advanced(by: .seconds(4))
            while await host.events.count < 2, ContinuousClock.now < secondDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let events = await host.events
            #expect(events.count == 2)
            let secondEvent = try #require(events.last)
            guard case let .awaitingPermission(secondPermission, secondRequestID) = secondEvent.state else {
                Issue.record("Expected second manual awaitingPermission event")
                await core.shutdown()
                return
            }
            #expect(secondRequestID == "\(baseRequestID):1")
            #expect(secondPermission.isAutoApprovable == false)
            #expect(secondPermission.description.contains("--force"))
            #expect(secondEvent.notification?.kind == .approval)
            let emittedOrigins = await host.emittedOrigins
            #expect(emittedOrigins.count == 1)
            #expect(emittedOrigins.first??.runtimeID == origin.runtimeID)
            #expect(emittedOrigins.first??.conversationID == origin.conversationID)

            // Duplicate PreToolUse for the same call must not reset or clobber the active generation-1 form.
            #expect(await core.deferIngress(nativeFrame, emit: { await host.emit($0) }))
            #expect(await core.pendingFormRequest() == secondRequestID)
            #expect(await sidecar.pending.isEmpty)

            // Stale generation-0 requestID can neither auto-approve nor manually answer generation 1.
            #expect(await core.autoApprovePermission(sessionID: "%1", requestID: firstRequestID) == false)
            #expect(await core.autoApprovePermission(sessionID: "%1", requestID: secondRequestID) == false)
            do {
                try await core.deliverVerifiedResponse(sessionID: "%1", requestID: firstRequestID, .permission(decision: .allow, appliedSuggestionID: nil))
                Issue.record("Expected stale generation-0 requestID to be rejected")
            } catch {
                #expect(error.localizedDescription.contains("no longer active"))
            }
            let manualCountBeforeSecond = await host.manualKeys.count

            // Manual approval/denial on generation-1 requestID succeeds against Prompt #2's terminal signature.
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: secondRequestID, .permission(decision: .deny, appliedSuggestionID: nil))
            #expect(await host.manualKeys.count == manualCountBeforeSecond + 1)
            #expect(await host.manualKeys.last == [.down, .delay(50), .down, .delay(50), .down, .delay(50), .enter])

            // Settling the step retires the watcher cleanly without emitting a third event.
            let settledHex = finalSettled.map { String(format: "%02x", $0) }.joined()
            #expect(sqlite3_exec(database, "UPDATE steps SET step_payload=X'\(settledHex)' WHERE idx=2", nil, nil, nil) == SQLITE_OK)
            await task.value
            #expect(await core.pendingFormTask() == nil)
            #expect(await core.pendingFormRequest() == nil)
            #expect(await host.events.count == 2)
            await core.shutdown()
        }
    }

    @Test("Identical follow-up prompt still publishes after settle delay, while single-prompt completion never double-publishes", .timeLimit(.minutes(1)), arguments: [true, false])
    func identicalFollowUpOrSingleCompletionBehavesCleanly(hasIdenticalFollowUp: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-identical-followup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try frame("PreToolUse", sequence: 10, permission: true, callID: AntigravityNativePermissionFixtures.callID, nativeContext: true)
        var payload = try #require(JSONSerialization.jsonObject(with: original.payload) as? [String: Any])
        payload["artifactDirectoryPath"] = root.appendingPathComponent("brain/\(AntigravityNativePermissionFixtures.conversationID)").path
        let context = try #require(AntigravityNativePermissionContext(payload: payload, callID: AntigravityNativePermissionFixtures.callID))
        try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)

        let firstPending = try #require(AntigravityNativePermissionFixtures.liveRequestedInteraction(from: AntigravityNativePermissionFixtures.reviewed))
        let legacyAnswered = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.answered))
        let answeredEntry = try #require(AntigravityNativeFields(legacyAnswered)?.single(147))
        let completedField147 = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 147, payload: answeredEntry)

        var connection: OpaquePointer?
        #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
        let database = try #require(connection)
        defer { sqlite3_close(database) }
        let firstHex = firstPending.map { String(format: "%02x", $0) }.joined()
        #expect(sqlite3_exec(database, "CREATE TABLE steps(idx,step_type,status,step_format,step_payload); INSERT INTO steps VALUES(2,132,9,0,X'\(firstHex)')", nil, nil, nil) == SQLITE_OK)

        let arrivals = AsyncStream<UInt64>.makeStream()
        let published = AsyncStream<PluginEvent>.makeStream()
        defer {
            arrivals.continuation.finish()
            published.continuation.finish()
        }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let host = FormIngressHost(AntigravityNativePermissionFixtures.agy16WrappedReviewedLines)
        await host.setOrigin(.init(
            pluginID: "antigravity",
            paneID: "%1",
            workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            conversationID: context.conversationID,
            processID: "123",
            runtimeID: "agy-runtime"
        ))
        await host.setPanes(["%1"])
        await core.setFormIngressHost(host)

        try await withDependencies {
            $0[AntigravityNativePermissionClient.self] = .liveValue
        } operation: {
            let nativeFrame = try IngressFrame(pluginID: "antigravity", context: original.context, payload: JSONSerialization.data(withJSONObject: payload))
            let handled = await core.deferIngress(nativeFrame, emit: { event in
                await host.emit(event)
                if case let .awaitingPermission(permission, requestID) = event.state, permission.isAutoApprovable {
                    #expect(await core.autoApprovePermission(sessionID: "%1", requestID: requestID))
                }
                published.continuation.yield(event)
            })
            #expect(handled)
            let task = try #require(await core.pendingFormTask())
            var arrival = arrivals.stream.makeAsyncIterator()
            #expect(await arrival.next() == 10)
            await sidecar.release(10)
            var publication = published.stream.makeAsyncIterator()
            _ = try #require(await publication.next())
            #expect(await host.events.count == 1)

            if hasIdenticalFollowUp {
                let secondHex = (firstPending + completedField147).map { String(format: "%02x", $0) }.joined()
                #expect(sqlite3_exec(database, "UPDATE steps SET step_payload=X'\(secondHex)' WHERE idx=2", nil, nil, nil) == SQLITE_OK)
                let deadline = ContinuousClock.now.advanced(by: .seconds(4))
                while await host.events.count < 2, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(await host.events.count == 2)
                if case let .awaitingPermission(secondPermission, secondRequestID) = await host.events.last?.state {
                    #expect(secondRequestID == "\(context.conversationID):step-0:\(AntigravityNativePermissionFixtures.callID):1")
                    #expect(secondPermission.isAutoApprovable == false)
                    try await core.deliverVerifiedResponse(sessionID: "%1", requestID: secondRequestID, .permission(decision: .allow, appliedSuggestionID: nil))
                    #expect(await host.manualKeys == [[.enter]])
                } else {
                    Issue.record("Expected generation-1 manual form even for identical prompt text")
                }
            } else {
                // Keep Prompt #1 on screen briefly while SQLite settles to answered-only (single confirmation): must never republish.
                try await Task.sleep(for: .milliseconds(250))
                #expect(await host.events.count == 1)
                let settledHex = legacyAnswered.map { String(format: "%02x", $0) }.joined()
                #expect(sqlite3_exec(database, "UPDATE steps SET step_payload=X'\(settledHex)' WHERE idx=2", nil, nil, nil) == SQLITE_OK)
                await task.value
                #expect(await host.events.count == 1)
                #expect(await core.pendingFormRequest() == nil)
            }
            await core.shutdown()
            await task.value
        }
    }

    @Test("Slow terminal redraw past the provisional threshold supersedes the provisional form with a fresh manual request", .timeLimit(.minutes(1)))
    func slowRedrawSupersedesProvisionalFollowUpForm() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-slow-redraw-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try frame("PreToolUse", sequence: 10, permission: true, callID: AntigravityNativePermissionFixtures.callID, nativeContext: true)
        var payload = try #require(JSONSerialization.jsonObject(with: original.payload) as? [String: Any])
        payload["artifactDirectoryPath"] = root.appendingPathComponent("brain/\(AntigravityNativePermissionFixtures.conversationID)").path
        let context = try #require(AntigravityNativePermissionContext(payload: payload, callID: AntigravityNativePermissionFixtures.callID))
        try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)

        let firstPending = try #require(AntigravityNativePermissionFixtures.liveRequestedInteraction(from: AntigravityNativePermissionFixtures.reviewed))
        let legacyAnswered = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.answered))
        let answeredEntry = try #require(AntigravityNativeFields(legacyAnswered)?.single(147))
        let completedField147 = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 147, payload: answeredEntry)
        let secondPending = try #require(AntigravityNativePermissionFixtures.liveRequestedCommandInteraction(
            from: AntigravityNativePermissionFixtures.reviewed,
            command: "git -C /private/fixture/SwiftTerm push fork main --delete-branch",
            reason: "Late-rendered second confirmation"
        )) + completedField147

        var connection: OpaquePointer?
        #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
        let database = try #require(connection)
        defer { sqlite3_close(database) }
        let firstHex = firstPending.map { String(format: "%02x", $0) }.joined()
        #expect(sqlite3_exec(database, "CREATE TABLE steps(idx,step_type,status,step_format,step_payload); INSERT INTO steps VALUES(2,132,9,0,X'\(firstHex)')", nil, nil, nil) == SQLITE_OK)

        let arrivals = AsyncStream<UInt64>.makeStream()
        let published = AsyncStream<PluginEvent>.makeStream()
        defer {
            arrivals.continuation.finish()
            published.continuation.finish()
        }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let firstLines = AntigravityNativePermissionFixtures.agy16WrappedReviewedLines
        let secondLines = [
            "Reason: Late-rendered second confirmation",
            "Requesting permission for:",
            "   git -C /private/fixture/SwiftTerm push fork main --delete-branch",
            "Run this command?",
            "> 1. Yes, run command",
            "2. Allow conversation",
            "3. Always allow",
            "4. No, cancel",
            "↑/↓ Navigate",
        ]
        let host = FormIngressHost(firstLines)
        await host.setOrigin(.init(
            pluginID: "antigravity",
            paneID: "%1",
            workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            conversationID: context.conversationID,
            processID: "123",
            runtimeID: "agy-runtime"
        ))
        await host.setPanes(["%1"])
        await core.setFormIngressHost(host)

        try await withDependencies {
            $0[AntigravityNativePermissionClient.self] = .liveValue
        } operation: {
            let nativeFrame = try IngressFrame(pluginID: "antigravity", context: original.context, payload: JSONSerialization.data(withJSONObject: payload))
            let handled = await core.deferIngress(nativeFrame, emit: { event in
                await host.emit(event)
                if case let .awaitingPermission(permission, requestID) = event.state, permission.isAutoApprovable {
                    #expect(await core.autoApprovePermission(sessionID: "%1", requestID: requestID))
                }
                published.continuation.yield(event)
            })
            #expect(handled)
            let task = try #require(await core.pendingFormTask())
            var arrival = arrivals.stream.makeAsyncIterator()
            #expect(await arrival.next() == 10)
            await sidecar.release(10)
            var publication = published.stream.makeAsyncIterator()
            _ = try #require(await publication.next())
            #expect(await host.permissionKeys == [[.enter]])

            // SQLite enters generation 1 while terminal stays on Prompt #1 past the 300ms provisional threshold (500ms).
            let secondHex = secondPending.map { String(format: "%02x", $0) }.joined()
            #expect(sqlite3_exec(database, "UPDATE steps SET step_payload=X'\(secondHex)' WHERE idx=2", nil, nil, nil) == SQLITE_OK)
            let provisionalDeadline = ContinuousClock.now.advanced(by: .seconds(4))
            while await host.events.count < 2, ContinuousClock.now < provisionalDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let baseRequestID = "\(context.conversationID):step-0:\(AntigravityNativePermissionFixtures.callID)"
            let provisionalID = "\(baseRequestID):1"
            guard case let .awaitingPermission(provisionalPerm, observedProvisionalID) = await host.events.last?.state else {
                Issue.record("Expected provisional generation-1 form after threshold")
                await core.shutdown()
                return
            }
            #expect(observedProvisionalID == provisionalID)
            #expect(provisionalPerm.isAutoApprovable == false)

            // Approving the provisional form before the real Prompt #2 redraws must fail closed without sending keys or stopping superseding.
            do {
                try await core.deliverVerifiedResponse(sessionID: "%1", requestID: provisionalID, .permission(decision: .allow, appliedSuggestionID: nil))
                Issue.record("Expected mismatched provisional approval before redraw to be rejected")
            } catch {
                #expect(error.localizedDescription.contains("still updating"))
            }
            #expect(await host.manualKeys.isEmpty)

            // Now the slow terminal finally renders the real Prompt #2 menu (~500ms after SQLite update).
            try await Task.sleep(for: .milliseconds(150))
            await host.setLines(secondLines)
            let supersededDeadline = ContinuousClock.now.advanced(by: .seconds(4))
            while await host.events.count < 3, ContinuousClock.now < supersededDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let events = await host.events
            #expect(events.count == 3)
            let finalEvent = try #require(events.last)
            guard case let .awaitingPermission(finalPerm, finalRequestID) = finalEvent.state else {
                Issue.record("Expected superseded generation-1 form with fresh requestID")
                await core.shutdown()
                return
            }
            #expect(finalRequestID == "\(baseRequestID):1:1")
            #expect(finalPerm.isAutoApprovable == false)
            #expect(finalPerm.description.contains("--delete-branch"))
            #expect(finalEvent.notification?.kind == .approval)

            // Superseded provisional requestID is rejected, duplicate PreToolUse does not reset, and new requestID works.
            #expect(await core.deferIngress(nativeFrame, emit: { await host.emit($0) }))
            #expect(await core.pendingFormRequest() == finalRequestID)
            do {
                try await core.deliverVerifiedResponse(sessionID: "%1", requestID: provisionalID, .permission(decision: .allow, appliedSuggestionID: nil))
                Issue.record("Expected superseded provisional requestID to be rejected")
            } catch {
                #expect(error.localizedDescription.contains("no longer active"))
            }
            #expect(await host.manualKeys.isEmpty)

            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: finalRequestID, .permission(decision: .deny, appliedSuggestionID: nil))
            #expect(await host.manualKeys == [[.down, .delay(50), .down, .delay(50), .down, .delay(50), .enter]])
            await core.shutdown()
            await task.value
        }
    }

    @Test("Transient nil terminal snapshots never confirm an old menu as final before or after provisional publish", .timeLimit(.minutes(1)), arguments: ["beforeProvisional", "afterProvisional"])
    func transientUnavailableTerminalSnapshotDoesNotLockInOldMenu(phase: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-nil-snapshot-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try frame("PreToolUse", sequence: 10, permission: true, callID: AntigravityNativePermissionFixtures.callID, nativeContext: true)
        var payload = try #require(JSONSerialization.jsonObject(with: original.payload) as? [String: Any])
        payload["artifactDirectoryPath"] = root.appendingPathComponent("brain/\(AntigravityNativePermissionFixtures.conversationID)").path
        let context = try #require(AntigravityNativePermissionContext(payload: payload, callID: AntigravityNativePermissionFixtures.callID))
        try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)

        let firstPending = try #require(AntigravityNativePermissionFixtures.liveRequestedInteraction(from: AntigravityNativePermissionFixtures.reviewed))
        let legacyAnswered = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.answered))
        let answeredEntry = try #require(AntigravityNativeFields(legacyAnswered)?.single(147))
        let completedField147 = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 147, payload: answeredEntry)
        let secondPending = try #require(AntigravityNativePermissionFixtures.liveRequestedCommandInteraction(
            from: AntigravityNativePermissionFixtures.reviewed,
            command: "git -C /private/fixture/SwiftTerm push fork main --tags",
            reason: "Second menu after transient nil capture"
        )) + completedField147

        var connection: OpaquePointer?
        #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
        let database = try #require(connection)
        defer { sqlite3_close(database) }
        let firstHex = firstPending.map { String(format: "%02x", $0) }.joined()
        #expect(sqlite3_exec(database, "CREATE TABLE steps(idx,step_type,status,step_format,step_payload); INSERT INTO steps VALUES(2,132,9,0,X'\(firstHex)')", nil, nil, nil) == SQLITE_OK)

        let arrivals = AsyncStream<UInt64>.makeStream()
        let published = AsyncStream<PluginEvent>.makeStream()
        defer {
            arrivals.continuation.finish()
            published.continuation.finish()
        }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let firstLines = AntigravityNativePermissionFixtures.agy16WrappedReviewedLines
        let secondLines = [
            "Reason: Second menu after transient nil capture",
            "Requesting permission for:",
            "   git -C /private/fixture/SwiftTerm push fork main --tags",
            "Run this command?",
            "> 1. Yes, run command",
            "2. Allow conversation",
            "3. Always allow",
            "4. No, cancel",
            "↑/↓ Navigate",
        ]
        let host = FormIngressHost(firstLines)
        await host.setOrigin(.init(
            pluginID: "antigravity",
            paneID: "%1",
            workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            conversationID: context.conversationID,
            processID: "123",
            runtimeID: "agy-runtime"
        ))
        await host.setPanes(["%1"])
        await core.setFormIngressHost(host)

        try await withDependencies {
            $0[AntigravityNativePermissionClient.self] = .liveValue
        } operation: {
            let nativeFrame = try IngressFrame(pluginID: "antigravity", context: original.context, payload: JSONSerialization.data(withJSONObject: payload))
            let handled = await core.deferIngress(nativeFrame, emit: { event in
                await host.emit(event)
                if case let .awaitingPermission(permission, requestID) = event.state, permission.isAutoApprovable {
                    #expect(await core.autoApprovePermission(sessionID: "%1", requestID: requestID))
                }
                published.continuation.yield(event)
            })
            #expect(handled)
            let task = try #require(await core.pendingFormTask())
            var arrival = arrivals.stream.makeAsyncIterator()
            #expect(await arrival.next() == 10)
            await sidecar.release(10)
            var publication = published.stream.makeAsyncIterator()
            _ = try #require(await publication.next())
            #expect(await host.permissionKeys == [[.enter]])

            let secondHex = secondPending.map { String(format: "%02x", $0) }.joined()
            if phase == "beforeProvisional" {
                // Make snapshot unavailable (e.g. copy mode) before advancing SQLite, then restore old menu A before new menu B.
                await host.setLines(nil)
                #expect(sqlite3_exec(database, "UPDATE steps SET step_payload=X'\(secondHex)' WHERE idx=2", nil, nil, nil) == SQLITE_OK)
                try await Task.sleep(for: .milliseconds(150))
                #expect(await host.events.count == 1)
                await host.setLines(firstLines)
                try await Task.sleep(for: .milliseconds(150))
                await host.setLines(secondLines)
            } else {
                #expect(sqlite3_exec(database, "UPDATE steps SET step_payload=X'\(secondHex)' WHERE idx=2", nil, nil, nil) == SQLITE_OK)
                let provisionalDeadline = ContinuousClock.now.advanced(by: .seconds(4))
                while await host.events.count < 2, ContinuousClock.now < provisionalDeadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(await host.events.count == 2)
                // Snapshot becomes nil (copy mode), returns to old menu A, then renders real menu B.
                await host.setLines(nil)
                try await Task.sleep(for: .milliseconds(150))
                await host.setLines(firstLines)
                try await Task.sleep(for: .milliseconds(150))
                await host.setLines(secondLines)
            }

            let finalDeadline = ContinuousClock.now.advanced(by: .seconds(4))
            while ContinuousClock.now < finalDeadline {
                if case let .awaitingPermission(permission, _) = await host.events.last?.state, permission.description.contains("--tags") {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard case let .awaitingPermission(finalPermission, finalRequestID) = await host.events.last?.state else {
                Issue.record("Expected real second menu to be published after transient nil snapshots")
                await core.shutdown()
                return
            }
            #expect(finalPermission.description.contains("--tags"))
            #expect(finalPermission.isAutoApprovable == false)

            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: finalRequestID, .permission(decision: .deny, appliedSuggestionID: nil))
            #expect(await host.manualKeys == [[.down, .delay(50), .down, .delay(50), .down, .delay(50), .enter]])
            await core.shutdown()
            await task.value
        }
    }

    @Test("Rewrapped old menu after native generation advance cannot be approved for the next command and still yields to the real second menu", .timeLimit(.minutes(1)))
    func rewrappedOldMenuCannotBeApprovedForNextCommand() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-rewrap-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try frame("PreToolUse", sequence: 10, permission: true, callID: AntigravityNativePermissionFixtures.callID, nativeContext: true)
        var payload = try #require(JSONSerialization.jsonObject(with: original.payload) as? [String: Any])
        payload["artifactDirectoryPath"] = root.appendingPathComponent("brain/\(AntigravityNativePermissionFixtures.conversationID)").path
        let context = try #require(AntigravityNativePermissionContext(payload: payload, callID: AntigravityNativePermissionFixtures.callID))
        try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)

        let firstPending = try #require(AntigravityNativePermissionFixtures.liveRequestedInteraction(from: AntigravityNativePermissionFixtures.reviewed))
        let legacyAnswered = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.answered))
        let answeredEntry = try #require(AntigravityNativeFields(legacyAnswered)?.single(147))
        let completedField147 = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 147, payload: answeredEntry)
        let secondPending = try #require(AntigravityNativePermissionFixtures.liveRequestedCommandInteraction(
            from: AntigravityNativePermissionFixtures.reviewed,
            command: "git -C /private/fixture/SwiftTerm push fork main --delete-branch",
            reason: "Second command requires explicit confirmation"
        )) + completedField147

        var connection: OpaquePointer?
        #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
        let database = try #require(connection)
        defer { sqlite3_close(database) }
        let firstHex = firstPending.map { String(format: "%02x", $0) }.joined()
        #expect(sqlite3_exec(database, "CREATE TABLE steps(idx,step_type,status,step_format,step_payload); INSERT INTO steps VALUES(2,132,9,0,X'\(firstHex)')", nil, nil, nil) == SQLITE_OK)

        let arrivals = AsyncStream<UInt64>.makeStream()
        let published = AsyncStream<PluginEvent>.makeStream()
        defer {
            arrivals.continuation.finish()
            published.continuation.finish()
        }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let firstLines = AntigravityNativePermissionFixtures.agy16WrappedReviewedLines
        let rewrappedFirstLines = [
            "Reason: Pushing to the `main` branch on remote `fork` updates the remote default branch and publishes GitHub Pages.",
            "Requesting permission for:",
            "   git -C /private/fixture/",
            "   SwiftTerm push fork main",
            "Run this command?",
            "> 1. Yes, run command",
            "2. Allow conversation",
            "3. Always allow",
            "4. No, cancel",
            "↑/↓ Navigate",
        ]
        let secondLines = [
            "Reason: Second command requires explicit confirmation",
            "Requesting permission for:",
            "   git -C /private/fixture/SwiftTerm push fork main --delete-branch",
            "Run this command?",
            "> 1. Yes, run command",
            "2. Allow conversation",
            "3. Always allow",
            "4. No, cancel",
            "↑/↓ Navigate",
        ]
        let host = FormIngressHost(firstLines)
        await host.setOrigin(.init(
            pluginID: "antigravity",
            paneID: "%1",
            workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            conversationID: context.conversationID,
            processID: "123",
            runtimeID: "agy-runtime"
        ))
        await host.setPanes(["%1"])
        await core.setFormIngressHost(host)

        try await withDependencies {
            $0[AntigravityNativePermissionClient.self] = .liveValue
        } operation: {
            let nativeFrame = try IngressFrame(pluginID: "antigravity", context: original.context, payload: JSONSerialization.data(withJSONObject: payload))
            let handled = await core.deferIngress(nativeFrame, emit: { event in
                await host.emit(event)
                if case let .awaitingPermission(permission, requestID) = event.state, permission.isAutoApprovable {
                    #expect(await core.autoApprovePermission(sessionID: "%1", requestID: requestID))
                }
                published.continuation.yield(event)
            })
            #expect(handled)
            let task = try #require(await core.pendingFormTask())
            var arrival = arrivals.stream.makeAsyncIterator()
            #expect(await arrival.next() == 10)
            await sidecar.release(10)
            var publication = published.stream.makeAsyncIterator()
            _ = try #require(await publication.next())
            #expect(await host.permissionKeys == [[.enter]])

            // SQLite advances to command B while terminal only rewraps old command A (changing permissionSignature).
            let secondHex = secondPending.map { String(format: "%02x", $0) }.joined()
            #expect(sqlite3_exec(database, "UPDATE steps SET step_payload=X'\(secondHex)' WHERE idx=2", nil, nil, nil) == SQLITE_OK)
            await host.setLines(rewrappedFirstLines)

            // Wait past the 300ms provisional window; even if provisionally published, rewrapped A must never be approvable.
            let provisionalDeadline = ContinuousClock.now.advanced(by: .seconds(4))
            while await host.events.count < 2, ContinuousClock.now < provisionalDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let activeID = try #require(await core.pendingFormRequest())
            do {
                try await core.deliverVerifiedResponse(sessionID: "%1", requestID: activeID, .permission(decision: .allow, appliedSuggestionID: nil))
                Issue.record("Expected rewrapped old menu A to be blocked from approving command B")
            } catch {
                #expect(error.localizedDescription.contains("still updating"))
            }
            #expect(await host.manualKeys.isEmpty)

            // Once real command B renders, watcher supersedes with a confirmed request that delivers cleanly.
            await host.setLines(secondLines)
            let finalDeadline = ContinuousClock.now.advanced(by: .seconds(4))
            while ContinuousClock.now < finalDeadline {
                if case let .awaitingPermission(permission, _) = await host.events.last?.state, permission.description.contains("--delete-branch") {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard case let .awaitingPermission(finalPermission, finalRequestID) = await host.events.last?.state else {
                Issue.record("Expected real second command B to supersede rewrapped old menu A")
                await core.shutdown()
                return
            }
            #expect(finalPermission.description.contains("--delete-branch"))
            #expect(finalPermission.isAutoApprovable == false)
            #expect(finalRequestID != activeID)
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: finalRequestID, .permission(decision: .deny, appliedSuggestionID: nil))
            #expect(await host.manualKeys == [[.down, .delay(50), .down, .delay(50), .down, .delay(50), .enter]])
            await core.shutdown()
            await task.value
        }
    }

    @Test("Prompt advancing from A to B while awaiting sidecar publishes B cleanly without locking stale A", .timeLimit(.minutes(1)), arguments: [false, true])
    func promptAdvancingWhileAwaitingSidecarPublishesSecondMenu(delayedRedraw: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-sidecar-advance-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try frame("PreToolUse", sequence: 10, permission: true, callID: AntigravityNativePermissionFixtures.callID, nativeContext: true)
        var payload = try #require(JSONSerialization.jsonObject(with: original.payload) as? [String: Any])
        payload["artifactDirectoryPath"] = root.appendingPathComponent("brain/\(AntigravityNativePermissionFixtures.conversationID)").path
        let context = try #require(AntigravityNativePermissionContext(payload: payload, callID: AntigravityNativePermissionFixtures.callID))
        try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)

        let firstPending = try #require(AntigravityNativePermissionFixtures.liveRequestedInteraction(from: AntigravityNativePermissionFixtures.reviewed))
        let legacyAnswered = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.answered))
        let answeredEntry = try #require(AntigravityNativeFields(legacyAnswered)?.single(147))
        let completedField147 = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 147, payload: answeredEntry)
        let secondPending = try #require(AntigravityNativePermissionFixtures.liveRequestedCommandInteraction(
            from: AntigravityNativePermissionFixtures.reviewed,
            command: "git -C /private/fixture/SwiftTerm push fork main --force",
            reason: "Advanced while awaiting sidecar"
        )) + completedField147

        var connection: OpaquePointer?
        #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
        let database = try #require(connection)
        defer { sqlite3_close(database) }
        let firstHex = firstPending.map { String(format: "%02x", $0) }.joined()
        #expect(sqlite3_exec(database, "CREATE TABLE steps(idx,step_type,status,step_format,step_payload); INSERT INTO steps VALUES(2,132,9,0,X'\(firstHex)')", nil, nil, nil) == SQLITE_OK)

        let arrivals = AsyncStream<UInt64>.makeStream()
        let published = AsyncStream<PluginEvent>.makeStream()
        defer {
            arrivals.continuation.finish()
            published.continuation.finish()
        }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let firstLines = AntigravityNativePermissionFixtures.agy16WrappedReviewedLines
        let secondLines = [
            "Reason: Advanced while awaiting sidecar",
            "Requesting permission for:",
            "   git -C /private/fixture/SwiftTerm push fork main --force",
            "Run this command?",
            "> 1. Yes, run command",
            "2. Allow conversation",
            "3. Always allow",
            "4. No, cancel",
            "↑/↓ Navigate",
        ]
        let host = FormIngressHost(firstLines)
        await host.setOrigin(.init(
            pluginID: "antigravity",
            paneID: "%1",
            workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            conversationID: context.conversationID,
            processID: "123",
            runtimeID: "agy-runtime"
        ))
        await host.setPanes(["%1"])
        await core.setFormIngressHost(host)

        try await withDependencies {
            $0[AntigravityNativePermissionClient.self] = .liveValue
        } operation: {
            let nativeFrame = try IngressFrame(pluginID: "antigravity", context: original.context, payload: JSONSerialization.data(withJSONObject: payload))
            let handled = await core.deferIngress(nativeFrame, emit: { event in
                await host.emit(event)
                published.continuation.yield(event)
            })
            #expect(handled)
            let task = try #require(await core.pendingFormTask())
            var arrival = arrivals.stream.makeAsyncIterator()
            #expect(await arrival.next() == 10)

            // While sidecar.handleIngress is suspended after capturing Menu A, user finishes A and advances to B.
            let secondHex = secondPending.map { String(format: "%02x", $0) }.joined()
            #expect(sqlite3_exec(database, "UPDATE steps SET step_payload=X'\(secondHex)' WHERE idx=2", nil, nil, nil) == SQLITE_OK)
            if !delayedRedraw {
                await host.setLines(secondLines)
            }
            await sidecar.release(10)

            var publication = published.stream.makeAsyncIterator()
            let initialEvent = try #require(await publication.next())
            if delayedRedraw {
                guard case let .awaitingPermission(_, staleID) = initialEvent.state else {
                    Issue.record("Expected initial provisional form when terminal lagged behind SQLite")
                    await core.shutdown()
                    return
                }
                do {
                    try await core.deliverVerifiedResponse(sessionID: "%1", requestID: staleID, .permission(decision: .allow, appliedSuggestionID: nil))
                    Issue.record("Expected mismatched stale A to be blocked before B renders")
                } catch {
                    #expect(error.localizedDescription.contains("still updating"))
                }
                #expect(await host.manualKeys.isEmpty)

                await host.setLines(secondLines)
                let deadline = ContinuousClock.now.advanced(by: .seconds(4))
                while ContinuousClock.now < deadline {
                    if case let .awaitingPermission(permission, _) = await host.events.last?.state, permission.description.contains("--force") {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
            }

            guard case let .awaitingPermission(finalPermission, finalRequestID) = await host.events.last?.state else {
                Issue.record("Expected second menu B to be published")
                await core.shutdown()
                return
            }
            #expect(finalPermission.description.contains("--force"))
            #expect(finalPermission.isAutoApprovable == false)

            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: finalRequestID, .permission(decision: .deny, appliedSuggestionID: nil))
            #expect(await host.manualKeys == [[.down, .delay(50), .down, .delay(50), .down, .delay(50), .enter]])
            await core.shutdown()
            await task.value
        }
    }

    @Test("Watcher expires an initially unbound form as soon as generation advances, blocking delivery during SQLite lock contention", .timeLimit(.minutes(1)))
    func watcherExpiresUnboundFormOnGenerationAdvanceEvenUnderLock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-watcher-expire-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try frame("PreToolUse", sequence: 10, permission: true, callID: AntigravityNativePermissionFixtures.callID, nativeContext: true)
        var payload = try #require(JSONSerialization.jsonObject(with: original.payload) as? [String: Any])
        payload["artifactDirectoryPath"] = root.appendingPathComponent("brain/\(AntigravityNativePermissionFixtures.conversationID)").path
        let context = try #require(AntigravityNativePermissionContext(payload: payload, callID: AntigravityNativePermissionFixtures.callID))
        try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)

        let firstPending = try #require(AntigravityNativePermissionFixtures.liveRequestedInteraction(from: AntigravityNativePermissionFixtures.reviewed))
        let legacyAnswered = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.answered))
        let answeredEntry = try #require(AntigravityNativeFields(legacyAnswered)?.single(147))
        let completedField147 = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 147, payload: answeredEntry)
        let secondPending = try #require(AntigravityNativePermissionFixtures.liveRequestedCommandInteraction(
            from: AntigravityNativePermissionFixtures.reviewed,
            command: "git -C /private/fixture/SwiftTerm push fork main --force",
            reason: "Second confirmation after lock"
        )) + completedField147

        var connection: OpaquePointer?
        #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
        let database = try #require(connection)
        defer { sqlite3_close(database) }
        let firstHex = firstPending.map { String(format: "%02x", $0) }.joined()
        #expect(sqlite3_exec(database, "CREATE TABLE steps(idx,step_type,status,step_format,step_payload); INSERT INTO steps VALUES(2,132,9,0,X'\(firstHex)')", nil, nil, nil) == SQLITE_OK)

        var lockConnection: OpaquePointer?
        defer {
            if let locker = lockConnection {
                _ = sqlite3_exec(locker, "ROLLBACK", nil, nil, nil)
                _ = sqlite3_close(locker)
            }
        }
        func acquireLock() throws {
            #expect(sqlite3_open(context.database.path, &lockConnection) == SQLITE_OK)
            let locker = try #require(lockConnection)
            #expect(sqlite3_exec(locker, "PRAGMA locking_mode=EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
            #expect(sqlite3_exec(locker, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
            #expect(sqlite3_exec(locker, "UPDATE steps SET status=status WHERE idx=2", nil, nil, nil) == SQLITE_OK)
        }
        func releaseLock() throws {
            if let locker = lockConnection {
                #expect(sqlite3_exec(locker, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
                #expect(sqlite3_close(locker) == SQLITE_OK)
                lockConnection = nil
            }
        }

        let arrivals = AsyncStream<UInt64>.makeStream()
        let published = AsyncStream<PluginEvent>.makeStream()
        let watcherSawAdvance = AsyncStream<Void>.makeStream()
        let resumeWatcherSnapshot = AsyncStream<Void>.makeStream()
        defer {
            arrivals.continuation.finish()
            published.continuation.finish()
            watcherSawAdvance.continuation.finish()
            resumeWatcherSnapshot.continuation.finish()
        }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let firstLines = AntigravityNativePermissionFixtures.agy16WrappedReviewedLines
        let secondLines = [
            "Reason: Second confirmation after lock",
            "Requesting permission for:",
            "   git -C /private/fixture/SwiftTerm push fork main --force",
            "Run this command?",
            "> 1. Yes, run command",
            "2. Allow conversation",
            "3. Always allow",
            "4. No, cancel",
            "↑/↓ Navigate",
        ]
        let host = FormIngressHost(firstLines)
        await host.setOrigin(.init(
            pluginID: "antigravity",
            paneID: "%1",
            workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            conversationID: context.conversationID,
            processID: "123",
            runtimeID: "agy-runtime"
        ))
        await host.setPanes(["%1"])
        await core.setFormIngressHost(host)

        try await withDependencies {
            $0[AntigravityNativePermissionClient.self] = .liveValue
        } operation: {
            // Hold exclusive lock during initial emit so Prompt #1 starts unbound (nativeGeneration == nil).
            try acquireLock()
            let nativeFrame = try IngressFrame(pluginID: "antigravity", context: original.context, payload: JSONSerialization.data(withJSONObject: payload))
            let handled = await core.deferIngress(nativeFrame, emit: { event in
                await host.emit(event)
                published.continuation.yield(event)
            })
            #expect(handled)
            let task = try #require(await core.pendingFormTask())
            var arrival = arrivals.stream.makeAsyncIterator()
            #expect(await arrival.next() == 10)
            await sidecar.release(10)
            var publication = published.stream.makeAsyncIterator()
            let firstEvent = try #require(await publication.next())
            guard case let .awaitingPermission(_, firstRequestID) = firstEvent.state else {
                Issue.record("Expected initial unbound awaitingPermission event")
                await core.shutdown()
                return
            }

            // Pause the watcher right on the first terminalSnapshot after it observes generation 1 (still during the 300ms wait).
            let baselineSnapshots = await host.snapshotCount
            await host.setOnSnapshot { count in
                guard count == baselineSnapshots + 1 else { return }
                watcherSawAdvance.continuation.yield()
                var resume = resumeWatcherSnapshot.stream.makeAsyncIterator()
                _ = await resume.next()
            }

            try releaseLock()
            let secondHex = secondPending.map { String(format: "%02x", $0) }.joined()
            #expect(sqlite3_exec(database, "UPDATE steps SET step_payload=X'\(secondHex)' WHERE idx=2", nil, nil, nil) == SQLITE_OK)

            var sawAdvance = watcherSawAdvance.stream.makeAsyncIterator()
            #expect(await sawAdvance.next() != nil)

            // Re-lock SQLite while watcher has not yet replaced firstRequestID; old unbound form must already be expired (0 keys).
            try acquireLock()
            do {
                try await core.deliverVerifiedResponse(sessionID: "%1", requestID: firstRequestID, .permission(decision: .allow, appliedSuggestionID: nil))
                Issue.record("Expected watcher-expired unbound form to reject delivery under SQLite lock")
            } catch {
                #expect(error.localizedDescription.contains("no longer active"))
            }
            #expect(await host.manualKeys.isEmpty)

            // Release lock, redraw Prompt #2, and let watcher proceed: Prompt #2 publishes and delivers cleanly.
            try releaseLock()
            await host.setOnSnapshot(nil)
            await host.setLines(secondLines)
            resumeWatcherSnapshot.continuation.yield()

            let secondDeadline = ContinuousClock.now.advanced(by: .seconds(4))
            while await host.events.count < 2, ContinuousClock.now < secondDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard case let .awaitingPermission(secondPerm, secondRequestID) = await host.events.last?.state else {
                Issue.record("Expected generation-1 manual form after watcher resumed")
                await core.shutdown()
                return
            }
            #expect(secondRequestID == "\(firstRequestID):1")
            #expect(secondPerm.description.contains("--force"))
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: secondRequestID, .permission(decision: .deny, appliedSuggestionID: nil))
            #expect(await host.manualKeys == [[.down, .delay(50), .down, .delay(50), .down, .delay(50), .enter]])
            await core.shutdown()
            await task.value
        }
    }

    @Test("Replacement PreToolUse arriving during the final confirmation snapshot prevents stale writes and stale emit", .timeLimit(.minutes(1)))
    func replacementDuringFinalConfirmationSnapshotDropsStaleEmit() async throws {
        let arrivals = AsyncStream<UInt64>.makeStream()
        let finalSnapshotReached = AsyncStream<Void>.makeStream()
        let releaseFinalSnapshot = AsyncStream<Void>.makeStream()
        defer {
            arrivals.continuation.finish()
            finalSnapshotReached.continuation.finish()
            releaseFinalSnapshot.continuation.finish()
        }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let host = FormIngressHost(NativeFormIngressKind.permission.lines)
        // Snapshot 1: watcher detection; Snapshot 2: post-sidecar refresh; Snapshot 3: final confirmedLines check.
        await host.setOnSnapshot { count in
            guard count == 3 else { return }
            finalSnapshotReached.continuation.yield()
            var release = releaseFinalSnapshot.stream.makeAsyncIterator()
            _ = await release.next()
        }
        await core.setFormIngressHost(host)

        var arrival = arrivals.stream.makeAsyncIterator()
        #expect(try await core.deferIngress(frame("PreToolUse", sequence: 10, permission: true), emit: { await host.emit($0) }))
        let firstTask = try #require(await core.pendingFormTask())
        #expect(await arrival.next() == 10)
        await sidecar.release(10)

        var reached = finalSnapshotReached.stream.makeAsyncIterator()
        #expect(await reached.next() != nil)

        // While the old task is suspended on its final confirmedLines snapshot, a replacement PreToolUse arrives on the same pane.
        await host.setOnSnapshot(nil)
        #expect(try await core.deferIngress(frame("PreToolUse", sequence: 20, permission: true), emit: { await host.emit($0) }))
        let replacementTask = try #require(await core.pendingFormTask())
        #expect(await arrival.next() == 20)

        // Release the old task's final snapshot (which still returns matching permission lines); it must not overwrite or emit.
        releaseFinalSnapshot.continuation.yield()
        await firstTask.value
        #expect(await host.events.isEmpty)
        #expect(await core.pendingFormRequest() == "conversation:step-0:call-20")

        // The replacement form publishes cleanly once released.
        await sidecar.release(20)
        try await waitForEvents(host)
        let events = await host.events
        #expect(events.count == 1)
        #expect(events.first?.sourceSequence == 20)
        if case let .awaitingPermission(_, requestID) = events.first?.state {
            #expect(requestID == "conversation:step-0:call-20")
        } else {
            Issue.record("Expected replacement permission form to publish")
        }
        await core.shutdown()
        await replacementTask.value
    }

    @Test("Automatic approval refuses an expired same-text form when watcher marks expiration during the final snapshot", .timeLimit(.minutes(1)))
    func autoApproveRejectsFormExpiredDuringFinalConfirmationSnapshot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-auto-expired-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try frame("PreToolUse", sequence: 10, permission: true, callID: AntigravityNativePermissionFixtures.callID, nativeContext: true)
        var payload = try #require(JSONSerialization.jsonObject(with: original.payload) as? [String: Any])
        payload["artifactDirectoryPath"] = root.appendingPathComponent("brain/\(AntigravityNativePermissionFixtures.conversationID)").path
        let context = try #require(AntigravityNativePermissionContext(payload: payload, callID: AntigravityNativePermissionFixtures.callID))
        try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)

        let firstPending = try #require(AntigravityNativePermissionFixtures.liveRequestedInteraction(from: AntigravityNativePermissionFixtures.reviewed))
        let legacyAnswered = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.answered))
        let answeredEntry = try #require(AntigravityNativeFields(legacyAnswered)?.single(147))
        let completedField147 = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 147, payload: answeredEntry)
        let sameTextSecondPending = firstPending + completedField147

        var connection: OpaquePointer?
        #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
        let database = try #require(connection)
        defer { sqlite3_close(database) }
        let firstHex = firstPending.map { String(format: "%02x", $0) }.joined()
        #expect(sqlite3_exec(database, "CREATE TABLE steps(idx,step_type,status,step_format,step_payload); INSERT INTO steps VALUES(2,132,9,0,X'\(firstHex)')", nil, nil, nil) == SQLITE_OK)

        let arrivals = AsyncStream<UInt64>.makeStream()
        let published = AsyncStream<PluginEvent>.makeStream()
        let autoFinalSnapshotReached = AsyncStream<Void>.makeStream()
        let releaseAutoFinalSnapshot = AsyncStream<Void>.makeStream()
        let watcherExpiredReached = AsyncStream<Void>.makeStream()
        let releaseWatcherSnapshot = AsyncStream<Void>.makeStream()
        defer {
            arrivals.continuation.finish()
            published.continuation.finish()
            autoFinalSnapshotReached.continuation.finish()
            releaseAutoFinalSnapshot.continuation.finish()
            watcherExpiredReached.continuation.finish()
            releaseWatcherSnapshot.continuation.finish()
        }
        let sidecar = FormTranslationSidecar(arrivals.continuation)
        let core = AntigravityPluginCore(sidecar: sidecar)
        let lines = AntigravityNativePermissionFixtures.agy16WrappedReviewedLines
        let host = FormIngressHost(lines)
        await host.setOrigin(.init(
            pluginID: "antigravity",
            paneID: "%1",
            workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            conversationID: context.conversationID,
            processID: "123",
            runtimeID: "agy-runtime"
        ))
        await host.setPanes(["%1"])
        await core.setFormIngressHost(host)

        try await withDependencies {
            $0[AntigravityNativePermissionClient.self] = .liveValue
        } operation: {
            let nativeFrame = try IngressFrame(pluginID: "antigravity", context: original.context, payload: JSONSerialization.data(withJSONObject: payload))
            let handled = await core.deferIngress(nativeFrame, emit: { event in
                await host.emit(event)
                published.continuation.yield(event)
            })
            #expect(handled)
            let task = try #require(await core.pendingFormTask())
            var arrival = arrivals.stream.makeAsyncIterator()
            #expect(await arrival.next() == 10)
            await sidecar.release(10)
            var publication = published.stream.makeAsyncIterator()
            let firstEvent = try #require(await publication.next())
            guard case let .awaitingPermission(firstPermission, firstRequestID) = firstEvent.state else {
                Issue.record("Expected initial auto-approvable awaitingPermission event")
                await core.shutdown()
                return
            }
            #expect(firstPermission.isAutoApprovable)

            // Snapshot base+1: deliverAutomaticPermission initial check;
            // Snapshot base+2: deliverAutomaticPermission final check after isAutoReview succeeded;
            // Snapshot base+3: watcher check right after marking firstRequestID expired on generation 1.
            let baselineSnapshots = await host.snapshotCount
            await host.setOnSnapshot { count in
                if count == baselineSnapshots + 2 {
                    autoFinalSnapshotReached.continuation.yield()
                    var release = releaseAutoFinalSnapshot.stream.makeAsyncIterator()
                    _ = await release.next()
                } else if count == baselineSnapshots + 3 {
                    watcherExpiredReached.continuation.yield()
                    var release = releaseWatcherSnapshot.stream.makeAsyncIterator()
                    _ = await release.next()
                }
            }

            // Simulate late YOLO toggle triggering autoApprovePermission on the already-open form.
            let autoTask = Task {
                await core.autoApprovePermission(sessionID: "%1", requestID: firstRequestID)
            }
            var autoReached = autoFinalSnapshotReached.stream.makeAsyncIterator()
            #expect(await autoReached.next() != nil)

            // User completes Prompt #1 in Terminal and enters a same-text Prompt #2 (56 + 147).
            let secondHex = sameTextSecondPending.map { String(format: "%02x", $0) }.joined()
            #expect(sqlite3_exec(database, "UPDATE steps SET step_payload=X'\(secondHex)' WHERE idx=2", nil, nil, nil) == SQLITE_OK)

            // Wait until watcher observes generation 1 and marks firstRequestID expired (still before replacing requestID).
            var watcherReached = watcherExpiredReached.stream.makeAsyncIterator()
            #expect(await watcherReached.next() != nil)
            #expect(await core.pendingFormRequest() == firstRequestID)

            // Resume autoApprovePermission's final snapshot (which still sees identical menu lines at cursor 1): must fail with 0 keys.
            releaseAutoFinalSnapshot.continuation.yield()
            #expect(await autoTask.value == false)
            #expect(await host.permissionKeys.isEmpty)

            // Entry-level check must also reject an already-expired form immediately with 0 keys.
            #expect(await core.autoApprovePermission(sessionID: "%1", requestID: firstRequestID) == false)
            #expect(await host.permissionKeys.isEmpty)

            // Resume watcher: generation-1 manual form publishes and accepts manual approval cleanly.
            await host.setOnSnapshot(nil)
            releaseWatcherSnapshot.continuation.yield()
            let secondDeadline = ContinuousClock.now.advanced(by: .seconds(4))
            while await host.events.count < 2, ContinuousClock.now < secondDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard case let .awaitingPermission(secondPerm, secondRequestID) = await host.events.last?.state else {
                Issue.record("Expected generation-1 manual form to publish after watcher resumed")
                await core.shutdown()
                return
            }
            #expect(secondRequestID == "\(firstRequestID):1")
            #expect(secondPerm.isAutoApprovable == false)
            try await core.deliverVerifiedResponse(sessionID: "%1", requestID: secondRequestID, .permission(decision: .allow, appliedSuggestionID: nil))
            #expect(await host.manualKeys == [[.enter]])
            await core.shutdown()
            await task.value
        }
    }
}

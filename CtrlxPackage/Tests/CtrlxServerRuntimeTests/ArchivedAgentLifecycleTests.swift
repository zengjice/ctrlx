import AntigravityPluginCore
import CodexPluginCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import OpenCodePluginCore
@testable import PiPluginCore

@MainActor
@Suite(.serialized)
struct ArchivedAgentLifecycleTests {
    // MARK: - Fake Plugin Core

    private actor StubForkResumeCore: AgentSessionResuming, AgentSourceSessionForking, AgentProviderForking {
        let id: String
        nonisolated let forkHasSideEffects: Bool
        let resumeDelay: Duration
        let forkDelay: Duration
        var validateForkError: Error?
        private(set) var resumeCallCount = 0
        private(set) var validateForkCallCount = 0
        private(set) var forkCallCount = 0
        private(set) var lastForkInvocation: AgentResumeInvocation?
        private(set) var lastResumeDescriptor: AgentResumeDescriptor?

        init(
            id: String,
            forkHasSideEffects: Bool = false,
            resumeDelay: Duration = .zero,
            forkDelay: Duration = .zero,
            validateForkError: Error? = nil
        ) {
            self.id = id
            self.forkHasSideEffects = forkHasSideEffects
            self.resumeDelay = resumeDelay
            self.forkDelay = forkDelay
            self.validateForkError = validateForkError
        }

        func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
        func handleIngress(_: IngressFrame) async -> PluginEvent? {
            nil
        }

        func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
        func refreshProjects() async { }
        func commandForLaunch(projectPath _: String) async -> LaunchCommand? {
            nil
        }

        func install(configRoot _: String?) async throws -> InstallResult {
            .alreadyInstalled
        }

        func uninstall(configRoot _: String?) async throws { }
        func installStatus(configRoot _: String?) async -> PluginInstallStatus {
            .notInstalled
        }

        func applySettings(_: Data) async -> SettingsResult {
            .applied
        }

        func shutdown() async { }
        func pruneClosedPanes(_: [ClosedPanePruneTarget], isProcessAlive _: @escaping @Sendable (Int32, String) -> Bool) async { }

        func recoveryDescriptor(sessionID: String, projectPath: String, invocation: AgentResumeInvocation?) async throws -> AgentResumeDescriptor {
            AgentResumeDescriptor(
                pluginID: id,
                sessionID: sessionID,
                projectPath: projectPath,
                configurationRoot: invocation?.configurationRoots.values.first ?? "/tmp/default",
                usesDefaultConfiguration: invocation?.configurationRoots.isEmpty ?? true,
                executable: invocation?.executable ?? id,
                arguments: invocation?.arguments ?? [],
                automaticResumeUnavailableReason: nil
            )
        }

        func commandForResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
            resumeCallCount += 1
            lastResumeDescriptor = descriptor
            if resumeDelay > .zero {
                try await Task.sleep(for: resumeDelay)
            }
            return AgentForkLaunch(command: LaunchCommand(command: id, args: ["--resume", descriptor.sessionID]))
        }

        func validateFork(
            sessionID _: String,
            projectPath _: String,
            locatingWith invocation: AgentResumeInvocation?,
            inheriting _: Bool,
            targetProviderID _: String?
        ) async throws {
            validateForkCallCount += 1
            lastForkInvocation = invocation
            if let validateForkError {
                throw AgentForkPreflightError(validateForkError)
            }
        }

        func commandForFork(sessionID: String, projectPath _: String) async throws -> AgentForkLaunch {
            try await recordFork(sessionID: sessionID, invocation: nil)
        }

        func commandForFork(sessionID: String, projectPath _: String, locatingWith invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
            try await recordFork(sessionID: sessionID, invocation: invocation)
        }

        func commandForFork(sessionID: String, projectPath _: String, inheriting invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
            try await recordFork(sessionID: sessionID, invocation: invocation)
        }

        func commandForFork(sessionID: String, projectPath _: String, targetProviderID _: String?) async throws -> AgentForkLaunch {
            try await recordFork(sessionID: sessionID, invocation: nil)
        }

        func commandForFork(sessionID: String, projectPath _: String, targetProviderID _: String?, locatingWith invocation: AgentResumeInvocation?) async throws -> AgentForkLaunch {
            try await recordFork(sessionID: sessionID, invocation: invocation)
        }

        private func recordFork(sessionID: String, invocation: AgentResumeInvocation?) async throws -> AgentForkLaunch {
            forkCallCount += 1
            lastForkInvocation = invocation
            if forkDelay > .zero {
                try await Task.sleep(for: forkDelay)
            }
            return AgentForkLaunch(command: LaunchCommand(command: id, args: ["--fork", sessionID]))
        }
    }

    private func makePaneState(
        paneId: String = "%1",
        windowId: String = "@1",
        sessionName: String = "ctrlx",
        roomID: UUID = UUID(),
        paneUUID: UUID = UUID(),
        serverID: String = "srv-1",
        pluginID: String? = "claude-code",
        sessionID: String? = UUID().uuidString,
        processRuntimeID: String? = "proc-1",
        state: AgentState = .doneWorking(summary: "Fixed the bug"),
        windowName: String = "Debug Auth",
        projectPath: String = "/tmp/repo",
        gitBranch: String? = "fix/auth"
    ) -> PaneState {
        var pane = PaneState(
            paneId: paneId,
            target: "\(sessionName):1.0",
            sessionName: sessionName,
            windowIndex: 1,
            tmuxWindowId: windowId,
            paneIndex: 0,
            isActive: true,
            windowName: windowName
        )
        pane.currentPath = projectPath
        pane.gitBranch = gitBranch
        pane.claudeSessionID = sessionID
        pane.workspaceIdentity = WorkspacePaneIdentity(
            serverID: serverID,
            sessionID: roomID,
            windowID: UUID(),
            paneID: paneUUID
        )
        if let pluginID {
            pane.agentSession = AgentSession(
                paneId: paneId,
                pluginID: pluginID,
                detectedProjectPath: projectPath,
                state: state,
                processRuntimeID: processRuntimeID
            )
        }
        return pane
    }

    // MARK: - Capture, Exit, Invalidation, Multi-Pane & Transcript Preview

    @Test("Tracker ignores plain shell and empty tabs, retains exited sessions after /exit, and invalidates when replaced")
    func trackerExitRetentionAndInvalidation() throws {
        let tracker = ArchivedAgentCaptureTracker()
        let roomID = UUID()
        let paneUUID = UUID()
        let firstSession = UUID().uuidString
        let secondSession = UUID().uuidString

        // Plain shell -> ignored.
        let shellPane = makePaneState(roomID: roomID, paneUUID: paneUUID, pluginID: nil, sessionID: nil)
        tracker.observeLivePane(shellPane)
        #expect(tracker.trackedSession(forPane: paneUUID) == nil)

        // Idle agent with no evidence -> makeRecord returns nil.
        let idlePane = makePaneState(roomID: roomID, paneUUID: paneUUID, pluginID: "claude-code", sessionID: firstSession, state: .idle)
        let firstDescriptor = AgentResumeDescriptor(
            pluginID: "claude-code",
            sessionID: firstSession,
            projectPath: "/tmp/repo",
            configurationRoot: "/tmp/.claude",
            usesDefaultConfiguration: false,
            executable: "/usr/local/bin/claude",
            automaticResumeUnavailableReason: nil
        )
        tracker.observeLivePane(idlePane, descriptor: firstDescriptor)
        let idleTracked = try #require(tracker.trackedSession(forPane: paneUUID))
        #expect(tracker.makeRecord(from: idleTracked, archiveNote: nil, archivedAt: Date(), canResume: true, canFork: true) == nil)

        // Conversation completes + fork lineage -> valid record, survives /exit back to shell.
        tracker.recordForkLineage(paneID: paneUUID, runtimePaneID: "%1", sourceTitle: "Parent Tab", sourceSessionID: UUID().uuidString)
        let activePane = makePaneState(roomID: roomID, paneUUID: paneUUID, pluginID: "claude-code", sessionID: firstSession, state: .doneWorking(summary: "All tests pass"))
        tracker.noteAgentSessionWillClear(activePane, descriptor: firstDescriptor)

        // Pane drops back to shell; exited session remains archivable.
        tracker.observeLivePane(shellPane)
        let afterExit = try #require(tracker.trackedSession(forPane: paneUUID))
        #expect(afterExit.agentExited)
        let record = try #require(tracker.makeRecord(from: afterExit, archiveNote: "Checked after /exit", archivedAt: Date(), canResume: true, canFork: true))
        #expect(record.summary.sessionID == firstSession)
        #expect(record.summary.note == "Checked after /exit")
        #expect(record.summary.forkedFromTitle == "Parent Tab")
        #expect(record.summary.lastReplyPreview == "All tests pass")

        // A new conversation starts in the same pane -> immediately invalidates the old session & descriptor!
        let newConversationPane = makePaneState(roomID: roomID, paneUUID: paneUUID, pluginID: "codex", sessionID: secondSession, processRuntimeID: "proc-2", state: .working)
        tracker.observeLivePane(newConversationPane)
        let replaced = try #require(tracker.trackedSession(forPane: paneUUID))
        #expect(replaced.pluginID == "codex")
        #expect(replaced.sessionID == secondSession)
        #expect(replaced.descriptor == nil)
        #expect(!replaced.agentExited)
        // New session in the same pane must NOT inherit the prior session's fork lineage!
        #expect(replaced.forkedFromTitle == nil)
        #expect(replaced.forkedFromSessionID == nil)
    }

    @Test("Fork lineage is consumed once by the initial forked session and cleared when switching sessions in the same pane")
    func forkLineageConsumedOnceAndClearedOnSessionSwitch() throws {
        let tracker = ArchivedAgentCaptureTracker()
        let roomID = UUID()
        let paneUUID = UUID()
        let parentSession = UUID().uuidString
        let forkedSessionA = UUID().uuidString
        let unrelatedSessionB = UUID().uuidString

        // Order 1: recordForkLineage arrives before first observeLivePane (passing both paneID and runtimePaneID).
        tracker.recordForkLineage(
            paneID: paneUUID,
            runtimePaneID: "%7",
            sourceTitle: "Fork Source",
            sourceSessionID: parentSession
        )
        let paneA = makePaneState(
            paneId: "%7",
            roomID: roomID,
            paneUUID: paneUUID,
            pluginID: "claude-code",
            sessionID: forkedSessionA,
            processRuntimeID: "proc-A"
        )
        tracker.observeLivePane(paneA)
        let trackedA = try #require(tracker.trackedSession(forPane: paneUUID))
        #expect(trackedA.forkedFromTitle == "Fork Source")
        #expect(trackedA.forkedFromSessionID == parentSession)

        // Switching to /new session B in the same pane (same plugin & process!) must NOT inherit A's fork lineage.
        let paneB = makePaneState(
            paneId: "%7",
            roomID: roomID,
            paneUUID: paneUUID,
            pluginID: "claude-code",
            sessionID: unrelatedSessionB,
            processRuntimeID: "proc-A"
        )
        tracker.observeLivePane(paneB)
        let trackedB = try #require(tracker.trackedSession(forPane: paneUUID))
        #expect(trackedB.sessionID == unrelatedSessionB)
        #expect(trackedB.forkedFromTitle == nil)
        #expect(trackedB.forkedFromSessionID == nil)

        // Order 2: observeLivePane runs BEFORE recordForkLineage, then pane switches to a third session C.
        let pane2UUID = UUID()
        let sessionC1 = UUID().uuidString
        let sessionC2 = UUID().uuidString
        tracker.observeLivePane(makePaneState(paneId: "%8", roomID: roomID, paneUUID: pane2UUID, sessionID: sessionC1, processRuntimeID: "proc-C"))
        tracker.recordForkLineage(paneID: pane2UUID, runtimePaneID: "%8", sourceTitle: "Late Parent", sourceSessionID: parentSession)
        #expect(tracker.trackedSession(forPane: pane2UUID)?.forkedFromSessionID == parentSession)

        tracker.observeLivePane(makePaneState(paneId: "%8", roomID: roomID, paneUUID: pane2UUID, sessionID: sessionC2, processRuntimeID: "proc-C"))
        let trackedC2 = try #require(tracker.trackedSession(forPane: pane2UUID))
        #expect(trackedC2.forkedFromTitle == nil)
        #expect(trackedC2.forkedFromSessionID == nil)
    }

    @Test("Skip-archive suppresses natural exit archiving across all panes in the tab")
    func skipArchiveAndNaturalExitEligibility() {
        let tracker = ArchivedAgentCaptureTracker()
        let pane1 = UUID()
        let pane2 = UUID()

        tracker.markExplicitCloseInFlight(paneIDs: [pane1, pane2], skipArchive: true)
        #expect(!tracker.consumeNaturalExitEligibility(for: pane1))
        tracker.finishExplicitClose(paneIDs: [pane1, pane2], succeeded: true)
        #expect(!tracker.consumeNaturalExitEligibility(for: pane1))
        #expect(!tracker.consumeNaturalExitEligibility(for: pane2))

        // Unrelated pane exiting naturally IS eligible.
        #expect(tracker.consumeNaturalExitEligibility(for: UUID()))
    }

    @Test("Bounded transcript preview extracts first user prompt and last reply on small and large files")
    func boundedTranscriptPreviewExtraction() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("archived-preview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("chat.jsonl")
        var lines: [String] = [
            #"{"role":"user","text":"First user prompt for debugging"}"#,
            #"{"role":"assistant","text":"Early assistant response"}"#,
        ]
        // Pad middle beyond maxBytes to force head+tail bounded reads.
        for idx in 0..<200 {
            lines.append(#"{"role":"assistant","text":"Middle filler \#(idx) \#(String(repeating: "x", count: 80))"}"#)
        }
        lines.append(#"{"role":"assistant","text":"Final root cause reply"}"#)
        try lines.joined(separator: "\n").write(to: fileURL, atomically: true, encoding: .utf8)

        let source = AgentChatSource(path: fileURL.path, root: tempDir.path, projectionVersion: 1) { data in
            guard
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                let role = obj["role"], let text = obj["text"] else { return nil }
            if role == "user" {
                return AgentChatRecord(input: text, parts: [])
            }
            return AgentChatRecord(input: nil, parts: [.reply(text)])
        }

        let preview = try ArchivedAgentCaptureTracker.extractTranscriptPreview(from: source, maxBytes: 4_096)
        #expect(preview.hasUserMessage)
        #expect(preview.firstPrompt == "First user prompt for debugging")
        #expect(preview.lastReply == "Final root cause reply")
    }

    // MARK: - All Five Plugins Configuration Roots

    @Test("Locating invocation preserves non-default configuration roots across all five native plugins")
    func fivePluginsLocatingInvocations() throws {
        let cases: [(plugin: String, root: String, expectedEnvKey: String, extraRoots: [String: String]?)] = [
            ("claude-code", "/custom/claude-cfg", "CLAUDE_CONFIG_DIR", nil),
            ("codex", "/custom/codex-home", "CODEX_HOME", nil),
            ("antigravity", "/custom/gemini-dir", "ANTIGRAVITY_GEMINI_DIR", ["XDG_CONFIG_HOME": "/custom/xdg"]),
            ("pi", "/custom/pi-agent", "PI_CODING_AGENT_DIR", nil),
            ("opencode", "/custom/opencode-dir", "OPENCODE_CONFIG_DIR", ["OPENCODE_CONFIG_DIR": "/custom/opencode-dir"]),
        ]

        for testCase in cases {
            let descriptor = AgentResumeDescriptor(
                pluginID: testCase.plugin,
                sessionID: UUID().uuidString,
                projectPath: "/tmp/project",
                configurationRoot: testCase.root,
                usesDefaultConfiguration: false,
                executable: "/opt/bin/\(testCase.plugin)",
                cliVersion: "1.6.3",
                arguments: ["--model", "test"],
                automaticResumeUnavailableReason: nil,
                providerID: "custom-provider",
                configurationRoots: testCase.extraRoots
            )
            let invocation = try #require(ArchivedAgentLaunchService.locatingInvocation(from: descriptor))
            #expect(invocation.configurationRoots[testCase.expectedEnvKey] == testCase.root)
            #expect(invocation.executable == "/opt/bin/\(testCase.plugin)")
            #expect(invocation.providerID == "custom-provider")
        }
    }

    // MARK: - Resume Dedup, Cross-Room Focus, Fork Idempotency & Hidden Room Restoration

    @Test("Concurrent Resume deduplicates at Host level and cross-Room active conversation focuses without spawning duplicate")
    func resumeDedupAndCrossRoomActiveDetection() async throws {
        let roomID = UUID()
        let otherRoomID = UUID()
        let sessionID = UUID().uuidString
        let stub = StubForkResumeCore(id: "claude-code", resumeDelay: .milliseconds(80))

        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let store = ArchivedAgentStore()
            let record = ArchivedAgentRecord(
                summary: ArchivedAgentTabSummary(
                    id: UUID(),
                    roomID: roomID,
                    roomName: "room-a",
                    pluginID: "claude-code",
                    sessionID: sessionID,
                    title: "Fix crash",
                    projectPath: "/tmp/project",
                    archivedAt: Date(),
                    lastActiveAt: Date()
                ),
                descriptor: AgentResumeDescriptor(
                    pluginID: "claude-code",
                    sessionID: sessionID,
                    projectPath: "/tmp/project",
                    configurationRoot: "/tmp/.claude",
                    usesDefaultConfiguration: true,
                    executable: "/usr/local/bin/claude",
                    automaticResumeUnavailableReason: nil
                )
            )
            let tx = try store.stagePendingArchive(targetKind: "window", targetPaneIDs: [UUID()], serverID: "srv", records: [record])
            try store.commitPendingArchive(transactionID: tx)

            var launchCount = 0
            var activeElsewhere: ActiveArchivedAgentMatch?
            let service = ArchivedAgentLaunchService(
                store: store,
                resumingCore: { $0 == "claude-code" ? stub : nil },
                forkingCore: { $0 == "claude-code" ? stub : nil },
                directoryExists: { _ in true },
                findActiveConversation: { _, _ in activeElsewhere },
                launchInRoom: { rec, _, _, _ in
                    launchCount += 1
                    return ArchivedAgentLaunchResult(
                        roomID: rec.summary.roomID,
                        roomName: rec.summary.roomName,
                        windowID: "@9",
                        paneID: "%9",
                        alreadyRunning: false,
                        restoredHiddenRoom: true
                    )
                }
            )

            // Two concurrent callers with DIFFERENT requestIDs race to Resume the same session.
            async let first = service.resume(roomID: roomID, id: record.id, requestID: UUID())
            async let second = service.resume(roomID: roomID, id: record.id, requestID: UUID())
            let (r1, r2) = try await (first, second)

            #expect(await stub.resumeCallCount == 1)
            #expect(launchCount == 1)
            #expect(r1.paneID == "%9")
            #expect(r2.paneID == "%9")
            #expect(r1.alreadyRunning != r2.alreadyRunning) // Exactly one spawned, one joined as alreadyRunning!

            // Now simulate conversation already active in a DIFFERENT Room -> returns cross-Room focus with zero new launch.
            activeElsewhere = ActiveArchivedAgentMatch(roomID: otherRoomID, roomName: "room-b", windowID: "@42", paneID: "%42")
            let r3 = try await service.resume(roomID: roomID, id: record.id, requestID: UUID())
            #expect(r3.alreadyRunning)
            #expect(r3.roomID == otherRoomID)
            #expect(r3.roomName == "room-b")
            #expect(r3.paneID == "%42")
            #expect(await stub.resumeCallCount == 1)
            #expect(launchCount == 1)
        }
    }

    @Test("Side-effecting Fork runs preflight first and enforces request-ID idempotency on retry after lost receipt")
    func sideEffectingForkPreflightAndIdempotency() async throws {
        let roomID = UUID()
        let sessionID = UUID().uuidString

        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let store = ArchivedAgentStore()
            let record = ArchivedAgentRecord(
                summary: ArchivedAgentTabSummary(
                    id: UUID(),
                    roomID: roomID,
                    roomName: "hidden-room",
                    pluginID: "antigravity",
                    sessionID: sessionID,
                    title: "Agy session",
                    projectPath: "/tmp/project",
                    archivedAt: Date(),
                    lastActiveAt: Date()
                ),
                descriptor: AgentResumeDescriptor(
                    pluginID: "antigravity",
                    sessionID: sessionID,
                    projectPath: "/tmp/project",
                    configurationRoot: "/Users/dev/.gemini",
                    usesDefaultConfiguration: true,
                    executable: "/usr/local/bin/agy",
                    cliVersion: "1.6.3",
                    automaticResumeUnavailableReason: nil
                )
            )
            let tx = try store.stagePendingArchive(targetKind: "window", targetPaneIDs: [UUID()], serverID: "srv", records: [record])
            try store.commitPendingArchive(transactionID: tx)

            // 1. Failing preflight blocks side-effecting commandForFork completely.
            let failingAgy = StubForkResumeCore(
                id: "antigravity",
                forkHasSideEffects: true,
                validateForkError: AgentResumeConfigurationError("Invalid SQLite state")
            )
            var launchCount = 0
            let failingService = ArchivedAgentLaunchService(
                store: store,
                resumingCore: { _ in failingAgy },
                forkingCore: { _ in failingAgy },
                directoryExists: { _ in true },
                findActiveConversation: { _, _ in nil },
                launchInRoom: { _, _, _, _ in
                    launchCount += 1
                    return ArchivedAgentLaunchResult(roomID: roomID, roomName: "hidden-room", windowID: "@1", paneID: "%1")
                }
            )
            await #expect(throws: Error.self) {
                _ = try await failingService.fork(roomID: roomID, id: record.id, requestID: UUID())
            }
            #expect(await failingAgy.validateForkCallCount == 1)
            #expect(await failingAgy.forkCallCount == 0)
            #expect(launchCount == 0)

            // 2. Successful side-effecting Fork retried with same requestID (e.g. lost network reply) executes ONLY ONCE!
            let workingAgy = StubForkResumeCore(id: "antigravity", forkHasSideEffects: true)
            let workingService = ArchivedAgentLaunchService(
                store: store,
                resumingCore: { _ in workingAgy },
                forkingCore: { _ in workingAgy },
                directoryExists: { _ in true },
                findActiveConversation: { _, _ in nil },
                launchInRoom: { rec, title, _, isFork in
                    launchCount += 1
                    #expect(isFork)
                    #expect(title == "Agy session fork")
                    return ArchivedAgentLaunchResult(
                        roomID: rec.summary.roomID,
                        roomName: "hidden-room 2",
                        windowID: "@7",
                        paneID: "%7",
                        alreadyRunning: false,
                        restoredHiddenRoom: true
                    )
                }
            )

            let retryRequestID = UUID()
            let firstResult = try await workingService.fork(roomID: roomID, id: record.id, requestID: retryRequestID)
            let retryResult = try await workingService.fork(roomID: roomID, id: record.id, requestID: retryRequestID)
            #expect(firstResult == retryResult)
            #expect(firstResult.restoredHiddenRoom)
            #expect(firstResult.roomID == roomID)
            #expect(await workingAgy.validateForkCallCount == 1)
            #expect(await workingAgy.forkCallCount == 1)
            #expect(launchCount == 1)
            // Original archive entry stays untouched after Fork.
            #expect(store.record(roomID: roomID, id: record.id) != nil)

            // Reusing the same requestID for a different record is rejected.
            await #expect(throws: ArchivedAgentLaunchError.self) {
                _ = try await workingService.fork(roomID: roomID, id: UUID(), requestID: retryRequestID)
            }
        }
    }

    @Test("Missing directory and unavailable plugin fail clearly without launching")
    func missingDirectoryAndUnavailablePluginDegradation() async throws {
        let roomID = UUID()

        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let store = ArchivedAgentStore()
            let record = ArchivedAgentRecord(
                summary: ArchivedAgentTabSummary(
                    id: UUID(),
                    roomID: roomID,
                    roomName: "work",
                    pluginID: "pi",
                    sessionID: UUID().uuidString,
                    title: "Pi tab",
                    projectPath: "/nonexistent/deleted-repo",
                    archivedAt: Date(),
                    lastActiveAt: Date()
                ),
                descriptor: AgentResumeDescriptor(
                    pluginID: "pi",
                    sessionID: UUID().uuidString,
                    projectPath: "/nonexistent/deleted-repo",
                    configurationRoot: "/tmp/pi",
                    usesDefaultConfiguration: false,
                    automaticResumeUnavailableReason: nil
                )
            )
            let tx = try store.stagePendingArchive(targetKind: "window", targetPaneIDs: [UUID()], serverID: "srv", records: [record])
            try store.commitPendingArchive(transactionID: tx)

            let missingDirService = ArchivedAgentLaunchService(
                store: store,
                resumingCore: { _ in StubForkResumeCore(id: "pi") },
                forkingCore: { _ in StubForkResumeCore(id: "pi") },
                directoryExists: { _ in false },
                findActiveConversation: { _, _ in nil },
                launchInRoom: { _, _, _, _ in
                    Issue.record("Should not launch when directory is missing")
                    return ArchivedAgentLaunchResult(roomID: roomID, roomName: "work", windowID: "@1", paneID: "%1")
                }
            )
            await #expect(throws: ArchivedAgentLaunchError.self) {
                _ = try await missingDirService.resume(roomID: roomID, id: record.id, requestID: UUID())
            }

            let missingPluginService = ArchivedAgentLaunchService(
                store: store,
                resumingCore: { _ in nil },
                forkingCore: { _ in nil },
                directoryExists: { _ in true },
                findActiveConversation: { _, _ in nil },
                launchInRoom: { _, _, _, _ in
                    Issue.record("Should not launch when plugin is unavailable")
                    return ArchivedAgentLaunchResult(roomID: roomID, roomName: "work", windowID: "@1", paneID: "%1")
                }
            )
            await #expect(throws: ArchivedAgentLaunchError.self) {
                _ = try await missingPluginService.fork(roomID: roomID, id: record.id, requestID: UUID())
            }
        }
    }

    @Test("Viewer remote access gates legacy Hosts, caches by revision, and invalidates on mutation or disconnect")
    func remoteAccessCapabilityGatingAndCache() async throws {
        let roomID = UUID()
        let rev1 = UUID()
        let cache = ArchivedAgentsMemoryCache()
        var supports = false
        var currentRevision: UUID? = rev1
        var requestCount = 0

        let entry = ArchivedAgentTabSummary(
            id: UUID(),
            roomID: roomID,
            roomName: "work",
            pluginID: "codex",
            sessionID: UUID().uuidString,
            title: "Cached item",
            projectPath: "/tmp/work",
            archivedAt: Date(),
            lastActiveAt: Date()
        )

        let access = ArchivedAgentsAccess.remote(
            roomID: roomID,
            revision: { currentRevision },
            supportsArchivedAgents: { supports },
            cache: cache
        ) { command in
            requestCount += 1
            switch command.operation {
            case .list:
                return .page(ArchivedAgentsPage(revision: currentRevision ?? rev1, entries: [entry], offset: 0, totalCount: 1, hasMore: false))
            case .setPinned:
                return .updated(revision: UUID(), entry: entry)
            default:
                return .updated(revision: UUID(), entry: nil)
            }
        }

        // Legacy Host rejected before hitting transport.
        await #expect(throws: ArchivedAgentsWire.Failure.self) {
            _ = try await access.list(0, 40)
        }
        #expect(requestCount == 0)

        // Modern Host caches by revision.
        supports = true
        let page1 = try await access.list(0, 40)
        #expect(page1.entries.count == 1)
        #expect(requestCount == 1)
        #expect(cache.peekCount(roomID: roomID, revision: rev1) == 1)

        // Second load with same revision hits cache (zero transport requests).
        let page2 = try await access.list(0, 40)
        #expect(page2.entries.count == 1)
        #expect(requestCount == 1)

        // Mutation invalidates cache.
        _ = try await access.setPinned(entry.id, true)
        #expect(cache.peekCount(roomID: roomID, revision: rev1) == nil)

        // Revision change fetches fresh page.
        currentRevision = UUID()
        _ = try await access.list(0, 40)
        #expect(requestCount == 3)
    }

    @Test("Multi-pane window close archives each valid conversation sharing archiveNote; whole-Room close preserves prior archives and archives all valid panes")
    func multiPaneAndWholeRoomArchiveSemantics() throws {
        let roomID = UUID()
        let tracker = ArchivedAgentCaptureTracker()

        try withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let store = ArchivedAgentStore()
            let now = Date(timeIntervalSince1970: 1_766_000_000)

            // Prior archived tab in the same Room before closing the whole Room.
            let priorRecord = ArchivedAgentRecord(
                summary: ArchivedAgentTabSummary(
                    id: UUID(),
                    roomID: roomID,
                    roomName: "work",
                    pluginID: "codex",
                    sessionID: UUID().uuidString,
                    title: "Earlier archived tab",
                    projectPath: "/tmp/work",
                    archivedAt: now.addingTimeInterval(-3_600),
                    lastActiveAt: now.addingTimeInterval(-3_600)
                ),
                descriptor: AgentResumeDescriptor(
                    pluginID: "codex",
                    sessionID: UUID().uuidString,
                    projectPath: "/tmp/work",
                    configurationRoot: "/tmp/.codex",
                    usesDefaultConfiguration: false,
                    automaticResumeUnavailableReason: nil
                )
            )
            let txPrior = try store.stagePendingArchive(targetKind: "window", targetPaneIDs: [UUID()], serverID: "srv-1", records: [priorRecord])
            try store.commitPendingArchive(transactionID: txPrior)

            // Multi-pane tab containing two distinct valid Agent conversations + one plain shell pane.
            let pane1ID = UUID()
            let pane2ID = UUID()
            let pane3ID = UUID()
            let sess1 = UUID().uuidString
            let sess2 = "ses_opencode123456"
            let pane1 = makePaneState(paneId: "%10", windowId: "@10", sessionName: "work", roomID: roomID, paneUUID: pane1ID, pluginID: "claude-code", sessionID: sess1, windowName: "Split Work")
            let pane2 = makePaneState(paneId: "%11", windowId: "@10", sessionName: "work", roomID: roomID, paneUUID: pane2ID, pluginID: "opencode", sessionID: sess2, windowName: "Split Work")
            let shellPane = makePaneState(paneId: "%12", windowId: "@10", sessionName: "work", roomID: roomID, paneUUID: pane3ID, pluginID: nil, sessionID: nil, windowName: "Split Work")

            let desc1 = AgentResumeDescriptor(pluginID: "claude-code", sessionID: sess1, projectPath: "/tmp/work", configurationRoot: "/tmp/.claude", usesDefaultConfiguration: true, automaticResumeUnavailableReason: nil)
            let desc2 = AgentResumeDescriptor(pluginID: "opencode", sessionID: sess2, projectPath: "/tmp/work", configurationRoot: "/tmp/.config/opencode", usesDefaultConfiguration: true, automaticResumeUnavailableReason: nil)

            tracker.observeLivePane(pane1, descriptor: desc1, now: now)
            tracker.observeLivePane(pane2, descriptor: desc2, now: now)
            tracker.observeLivePane(shellPane, now: now)

            let sharedNote = "Closing room after release verification"
            let batch: [ArchivedAgentRecord] = [pane1ID, pane2ID, pane3ID].compactMap { paneUUID in
                guard let tracked = tracker.trackedSession(forPane: paneUUID) else { return nil }
                return tracker.makeRecord(from: tracked, archiveNote: sharedNote, archivedAt: now, canResume: true, canFork: true)
            }
            #expect(batch.count == 2)
            #expect(batch.allSatisfy { $0.summary.note == sharedNote })

            // Whole-Room close commits both new panes while preserving the earlier archived tab.
            let txRoom = try store.stagePendingArchive(
                targetKind: "session",
                targetPaneIDs: [pane1ID, pane2ID, pane3ID],
                serverID: "srv-1",
                records: batch
            )
            try store.commitPendingArchive(transactionID: txRoom)

            let allRoomEntries = store.list(roomID: roomID).entries
            #expect(allRoomEntries.count == 3)
            #expect(allRoomEntries.contains(where: { $0.title == "Earlier archived tab" }))
            #expect(allRoomEntries.filter { $0.note == sharedNote }.count == 2)
        }
    }

    @Test("ViewerRelayClient rejects disconnected archive commands immediately without touching transport")
    func viewerRelayClientDisconnectedRejection() async {
        let client = ViewerRelayClient()
        #expect(!client.hostSupportsArchivedAgents)

        let manageResult = await client.sendCommand(
            ManageArchivedAgents(operation: .list(roomID: UUID(), offset: 0, limit: 20)),
            paneId: ""
        )
        if case let .failure(error as ViewerRelayClientError) = manageResult {
            #expect(error.localizedDescription == ViewerRelayClientError.notConnected.localizedDescription)
        } else {
            Issue.record("Expected disconnected failure for ManageArchivedAgents")
        }
    }

    // MARK: - Review Round 1 Regression Coverage (#1, #2, #4, #5, #8)

    @Test("Resume blocks duplicate launches during the startup window before the resumed pane reports its session ID")
    func resumeDeduplicatesDuringStartupWindowBeforeSessionReports() async throws {
        let roomID = UUID()
        let sessionID = UUID().uuidString
        let stub = StubForkResumeCore(id: "claude-code")

        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let store = ArchivedAgentStore()
            let record = ArchivedAgentRecord(
                summary: ArchivedAgentTabSummary(
                    id: UUID(),
                    roomID: roomID,
                    roomName: "work",
                    pluginID: "claude-code",
                    sessionID: sessionID,
                    title: "Startup race",
                    projectPath: "/tmp/work",
                    archivedAt: Date(),
                    lastActiveAt: Date()
                ),
                descriptor: AgentResumeDescriptor(
                    pluginID: "claude-code",
                    sessionID: sessionID,
                    projectPath: "/tmp/work",
                    configurationRoot: "/tmp/.claude",
                    usesDefaultConfiguration: true,
                    executable: "/usr/local/bin/claude",
                    automaticResumeUnavailableReason: nil
                )
            )
            let tx = try store.stagePendingArchive(targetKind: "window", targetPaneIDs: [UUID()], serverID: "srv", records: [record])
            try store.commitPendingArchive(transactionID: tx)

            var launchCount = 0
            let pendingPaneAlive = LockIsolated(true)
            let service = ArchivedAgentLaunchService(
                store: store,
                resumingCore: { $0 == "claude-code" ? stub : nil },
                forkingCore: { $0 == "claude-code" ? stub : nil },
                directoryExists: { _ in true },
                // Live tracker still hasn't received the sessionID from the booting CLI.
                findActiveConversation: { _, _ in nil },
                findPendingResumedPane: { launched, _, _, _ in
                    guard pendingPaneAlive.value else { return nil }
                    return ActiveArchivedAgentMatch(
                        roomID: launched.roomID,
                        roomName: launched.roomName,
                        windowID: launched.windowID,
                        paneID: launched.paneID
                    )
                },
                launchInRoom: { rec, _, _, _ in
                    launchCount += 1
                    return ArchivedAgentLaunchResult(
                        roomID: rec.summary.roomID,
                        roomName: rec.summary.roomName,
                        windowID: "@\(50 + launchCount)",
                        paneID: "%\(50 + launchCount)",
                        alreadyRunning: false,
                        restoredHiddenRoom: false
                    )
                }
            )

            // 1. First caller spawns pane %51.
            let first = try await service.resume(roomID: roomID, id: record.id, requestID: UUID())
            #expect(!first.alreadyRunning)
            #expect(first.paneID == "%51")
            #expect(launchCount == 1)

            // 2. Second caller (different requestID!) arrives while %51 is still booting -> focuses %51 without spawning duplicate!
            let second = try await service.resume(roomID: roomID, id: record.id, requestID: UUID())
            #expect(second.alreadyRunning)
            #expect(second.paneID == "%51")
            #expect(launchCount == 1)
            #expect(await stub.resumeCallCount == 1)

            // 3. Once %51 exits/closes, a subsequent Resume spawns a fresh pane %52 cleanly.
            pendingPaneAlive.setValue(false)
            let third = try await service.resume(roomID: roomID, id: record.id, requestID: UUID())
            #expect(!third.alreadyRunning)
            #expect(third.paneID == "%52")
            #expect(launchCount == 2)
        }
    }

    @Test("Real Pi and OpenCode archive previews archive resumed idle conversations with notes while filtering empty sessions")
    func piAndOpenCodeNativeArchivePreviewHandlesResumedIdleAndFiltersEmpty() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("archived-pi-opencode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Real Pi JSONL: empty session (header + ctrlx.launch only) vs resumed session with user/assistant messages.
        let piEmptyID = UUID().uuidString
        let piActiveID = UUID().uuidString
        let piEmptyFile = tempDir.appendingPathComponent("session_\(piEmptyID).jsonl")
        let piActiveFile = tempDir.appendingPathComponent("session_\(piActiveID).jsonl")

        let emptyJSONL = """
        {"type":"session","version":3,"id":"\(piEmptyID)","cwd":"/tmp/pi-proj"}
        {"type":"custom","customType":"ctrlx.launch","data":{"complete":true,"arguments":[]}}
        """
        let activeJSONL = """
        {"type":"session","version":3,"id":"\(piActiveID)","cwd":"/tmp/pi-proj"}
        {"type":"custom","customType":"ctrlx.launch","data":{"complete":true,"arguments":["--session-dir","\(tempDir.path)"]}}
        {"type":"message","id":"m1","message":{"role":"user","content":"Investigate Pi resume archival"}}
        {"type":"message","id":"m2","message":{"role":"assistant","content":[{"type":"text","text":"Root cause confirmed in tracker."}]}}
        """
        try emptyJSONL.write(to: piEmptyFile, atomically: true, encoding: .utf8)
        try activeJSONL.write(to: piActiveFile, atomically: true, encoding: .utf8)

        let piCore = withDependencies {
            $0[PiSessionClient.self] = .liveValue
        } operation: {
            PiPluginCore(sidecar: EchoPluginCore())
        }
        let piInvocation = AgentResumeInvocation(
            executable: "/usr/local/bin/pi",
            arguments: ["--session-dir", tempDir.path],
            configurationRoots: ["PI_CODING_AGENT_SESSION_DIR": tempDir.path]
        )

        let piEmptyPreview = try #require(await withDependencies {
            $0[PiSessionClient.self] = .liveValue
        } operation: {
            try await piCore.archivePreview(sessionID: piEmptyID, invocation: piInvocation)
        })
        #expect(!piEmptyPreview.hasUserMessage)
        #expect(piEmptyPreview.firstPrompt == nil)
        #expect(piEmptyPreview.lastReply == nil)

        let piActivePreview = try #require(await withDependencies {
            $0[PiSessionClient.self] = .liveValue
        } operation: {
            try await piCore.archivePreview(sessionID: piActiveID, invocation: piInvocation)
        })
        #expect(piActivePreview.hasUserMessage)
        #expect(piActivePreview.firstPrompt == "Investigate Pi resume archival")
        #expect(piActivePreview.lastReply == "Root cause confirmed in tracker.")

        // Verify resumed idle Pi pane + tracker enrichment produces an archive record preserving archiveNote,
        // while the empty Pi session is still filtered out.
        let tracker = ArchivedAgentCaptureTracker()
        let roomID = UUID()
        let activePaneID = UUID()
        let emptyPaneID = UUID()
        let (activePiDescriptor, emptyPiDescriptor) = try await withDependencies {
            $0[PiSessionClient.self] = .liveValue
        } operation: {
            let active = try await piCore.recoveryDescriptor(sessionID: piActiveID, projectPath: "/tmp/pi-proj", invocation: piInvocation)
            let empty = try await piCore.recoveryDescriptor(sessionID: piEmptyID, projectPath: "/tmp/pi-proj", invocation: piInvocation)
            return (active, empty)
        }

        tracker.observeLivePane(
            makePaneState(paneId: "%20", roomID: roomID, paneUUID: activePaneID, pluginID: "pi", sessionID: piActiveID, state: .idle),
            descriptor: activePiDescriptor
        )
        tracker.observeLivePane(
            makePaneState(paneId: "%21", roomID: roomID, paneUUID: emptyPaneID, pluginID: "pi", sessionID: piEmptyID, state: .idle),
            descriptor: emptyPiDescriptor
        )
        tracker.updatePreviews(
            firstPrompt: piActivePreview.firstPrompt,
            lastReply: piActivePreview.lastReply,
            hasConversationEvidence: piActivePreview.hasUserMessage,
            forPane: activePaneID,
            pluginID: "pi",
            sessionID: piActiveID
        )
        tracker.updatePreviews(
            firstPrompt: piEmptyPreview.firstPrompt,
            lastReply: piEmptyPreview.lastReply,
            hasConversationEvidence: piEmptyPreview.hasUserMessage,
            forPane: emptyPaneID,
            pluginID: "pi",
            sessionID: piEmptyID
        )

        let activeTracked = try #require(tracker.trackedSession(forPane: activePaneID))
        let piRecord = try #require(tracker.makeRecord(from: activeTracked, archiveNote: "Keep Pi note", archivedAt: Date(), canResume: true, canFork: true))
        #expect(piRecord.summary.note == "Keep Pi note")
        #expect(piRecord.summary.firstPromptPreview == "Investigate Pi resume archival")
        #expect(piRecord.summary.lastReplyPreview == "Root cause confirmed in tracker.")

        let emptyTracked = try #require(tracker.trackedSession(forPane: emptyPaneID))
        #expect(tracker.makeRecord(from: emptyTracked, archiveNote: "Should skip", archivedAt: Date(), canResume: true, canFork: true) == nil)

        // 2. Real OpenCode export --pure: empty messages vs resumed conversation with visible user/assistant text.
        let openCodeCore = OpenCodePluginCore(sidecar: EchoPluginCore())
        let ocEmptyID = "ses_empty123456"
        let ocActiveID = "ses_active123456"

        try await withDependencies {
            $0[ProcessRunner.self].runStreamingCancellable = { _, args, env, timeout, maxStderrBytes, onChunk in
                #expect(env?["TMUX_PANE"] == "")
                #expect(timeout == OpenCodePluginCore.archivePreviewTimeoutSeconds)
                #expect(maxStderrBytes == OpenCodePluginCore.archivePreviewMaxStderrBytes)
                if args == ["export", "--pure", ocEmptyID] {
                    let json = #"{"info":{"id":"ses_empty123456","directory":"/tmp/oc"},"messages":[]}"#
                    onChunk(Data(json.utf8))
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args == ["export", "--pure", ocActiveID] {
                    let json = """
                    {
                      "info": {"id": "ses_active123456", "directory": "/tmp/oc"},
                      "messages": [
                        {"info": {"role": "user"}, "parts": [{"type": "text", "text": "Synthetic preface", "synthetic": true}, {"type": "text", "text": "Check OpenCode idle close"}]},
                        {"info": {"role": "assistant"}, "parts": [{"type": "text", "text": "Fixed via archivePreview."}]}
                      ]
                    }
                    """
                    onChunk(Data(json.utf8))
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                return .init(exitCode: 1, stdout: Data(), stderr: Data())
            }
        } operation: {
            let emptyPreview = try #require(try await openCodeCore.archivePreview(sessionID: ocEmptyID, invocation: nil))
            #expect(!emptyPreview.hasUserMessage)

            let activePreview = try #require(try await openCodeCore.archivePreview(sessionID: ocActiveID, invocation: nil))
            #expect(activePreview.hasUserMessage)
            #expect(activePreview.firstPrompt == "Check OpenCode idle close")
            #expect(activePreview.lastReply == "Fixed via archivePreview.")
        }
    }

    @Test("Custom-directory Fork locates real Pi --session-dir and real Traex TRAE_HOME sessions")
    func customDirectoryForkLocatesRealPiAndTraex() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("archived-custom-fork-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let roomID = UUID()

        // 1. Real PiPluginCore with custom --session-dir and default PI_CODING_AGENT_DIR.
        let piSessionID = UUID().uuidString
        let piSessionDir = tempDir.appendingPathComponent("custom-pi-sessions")
        try FileManager.default.createDirectory(at: piSessionDir, withIntermediateDirectories: true)
        let piFile = piSessionDir.appendingPathComponent("session_\(piSessionID).jsonl")
        let piContent = """
        {"type":"session","version":3,"id":"\(piSessionID)","cwd":"/tmp/pi-repo"}
        {"type":"custom","customType":"ctrlx.launch","data":{"complete":true,"arguments":["--session-dir","\(piSessionDir.path)"]}}
        """
        try piContent.write(to: piFile, atomically: true, encoding: .utf8)

        let piCore = withDependencies {
            $0[PiSessionClient.self] = .liveValue
        } operation: {
            PiPluginCore(sidecar: EchoPluginCore())
        }
        let piDescriptor = try await withDependencies {
            $0[PiSessionClient.self] = .liveValue
        } operation: {
            try await piCore.recoveryDescriptor(
                sessionID: piSessionID,
                projectPath: "/tmp/pi-repo",
                invocation: AgentResumeInvocation(
                    executable: "/usr/local/bin/pi",
                    arguments: [],
                    configurationRoots: ["PI_CODING_AGENT_SESSION_DIR": piSessionDir.path]
                )
            )
        }
        #expect(piDescriptor.usesDefaultConfiguration)
        let piLocating = try #require(ArchivedAgentLaunchService.locatingInvocation(from: piDescriptor))
        #expect(piLocating.configurationRoots["PI_CODING_AGENT_SESSION_DIR"] == piSessionDir.path)

        // 2. Real Traex (CodexPluginCore distribution: .traex) with custom TRAE_HOME.
        let traexSessionID = UUID().uuidString
        let customTraeHome = tempDir.appendingPathComponent("custom-trae-home")
        let traexRolloutDir = customTraeHome.appendingPathComponent("cli/sessions/2026/12/25")
        try FileManager.default.createDirectory(at: traexRolloutDir, withIntermediateDirectories: true)
        let traexRollout = traexRolloutDir.appendingPathComponent("rollout-2026-12-25T00-00-00-\(traexSessionID).jsonl")
        try Data("{\"type\":\"session_meta\"}\n".utf8).write(to: traexRollout)

        let traexCore = CodexPluginCore(distribution: .traex)
        let traexDescriptor = AgentResumeDescriptor(
            pluginID: "traex",
            sessionID: traexSessionID,
            projectPath: "/tmp/traex-repo",
            configurationRoot: customTraeHome.path,
            usesDefaultConfiguration: false,
            executable: "/usr/local/bin/traex",
            automaticResumeUnavailableReason: nil
        )
        let traexLocating = try #require(ArchivedAgentLaunchService.locatingInvocation(from: traexDescriptor))
        #expect(traexLocating.configurationRoots["TRAE_HOME"] == customTraeHome.path)
        #expect(traexLocating.configurationRoots["TRAEX_HOME"] == nil)

        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PiSessionClient.self] = .liveValue
            $0[AgentForkHistoryClient.self] = .liveValue
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let store = ArchivedAgentStore()
            let piRecord = ArchivedAgentRecord(
                summary: ArchivedAgentTabSummary(
                    id: UUID(),
                    roomID: roomID,
                    roomName: "work",
                    pluginID: "pi",
                    sessionID: piSessionID,
                    title: "Custom Pi",
                    projectPath: "/tmp/pi-repo",
                    archivedAt: Date(),
                    lastActiveAt: Date()
                ),
                descriptor: piDescriptor
            )
            let traexRecord = ArchivedAgentRecord(
                summary: ArchivedAgentTabSummary(
                    id: UUID(),
                    roomID: roomID,
                    roomName: "work",
                    pluginID: "traex",
                    sessionID: traexSessionID,
                    title: "Custom Traex",
                    projectPath: "/tmp/traex-repo",
                    archivedAt: Date(),
                    lastActiveAt: Date()
                ),
                descriptor: traexDescriptor
            )
            let tx = try store.stagePendingArchive(targetKind: "session", targetPaneIDs: [UUID()], serverID: "srv", records: [piRecord, traexRecord])
            try store.commitPendingArchive(transactionID: tx)

            var capturedLaunches: [String: AgentForkLaunch] = [:]
            let service = ArchivedAgentLaunchService(
                store: store,
                resumingCore: { $0 == "pi" ? piCore : ($0 == "traex" ? traexCore : nil) },
                forkingCore: { $0 == "pi" ? piCore : ($0 == "traex" ? traexCore : nil) },
                directoryExists: { _ in true },
                findActiveConversation: { _, _ in nil },
                launchInRoom: { rec, _, launch, _ in
                    capturedLaunches[rec.summary.pluginID] = launch
                    return ArchivedAgentLaunchResult(roomID: roomID, roomName: "work", windowID: "@1", paneID: "%1")
                }
            )

            _ = try await service.fork(roomID: roomID, id: piRecord.id, requestID: UUID())
            let piLaunch = try #require(capturedLaunches["pi"])
            #expect(piLaunch.command.args.contains("--fork"))
            #expect(piLaunch.command.args.contains(where: { $0.contains(piSessionID) }))

            _ = try await service.fork(roomID: roomID, id: traexRecord.id, requestID: UUID())
            let traexLaunch = try #require(capturedLaunches["traex"])
            #expect(traexLaunch.command.env["TRAE_HOME"] == customTraeHome.path)
            #expect(traexLaunch.command.args.contains("fork"))
            #expect(traexLaunch.command.args.contains(traexSessionID))
        }
    }

    @Test("HostResourceRoomStore.reopen clears closed tombstone so a restored hidden Room supports resources again")
    func resourceRoomStoreReopenRestoresClosedRoomUUID() throws {
        let store = HostResourceRoomStore()
        let roomID = UUID()
        let identity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: UUID(), paneID: UUID())
        let pane = PaneInfo(
            paneId: "%1",
            target: "work:1.0",
            sessionName: "work",
            windowIndex: 1,
            tmuxWindowId: "@1",
            paneIndex: 0,
            command: "claude",
            currentPath: "/tmp/work",
            width: 120,
            height: 40,
            isActive: true,
            windowName: "Agent",
            workspaceIdentity: identity
        )

        store.update([pane])
        #expect(try store.resolve(roomID).id == roomID)

        // Whole-room close tombstones the UUID.
        store.remove(roomID)
        #expect(throws: Error.self) { _ = try store.resolve(roomID) }
        store.update([pane])
        #expect(store.availableSessions.isEmpty)

        // Restoring the hidden Room from archive calls reopen(roomID) before refreshing panes.
        store.reopen(roomID)
        store.update([pane])
        let restored = try store.resolve(roomID)
        #expect(restored.id == roomID)
        #expect(store.availableSessions.map(\.id) == [roomID])
        #expect(store.setPinned(true, id: roomID))
    }

    @Test("Close guard re-validates closing panes and aborts before closing when session identity drifts mid-preparation")
    func closeGuardDetectsSessionDriftMidPreparation() async throws {
        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()
            let roomID = UUID()
            let windowUUID = UUID()
            let paneUUID = UUID()
            let sessionA = UUID().uuidString
            let sessionB = UUID().uuidString
            let sessionC = UUID().uuidString

            var initialPane = makePaneState(
                paneId: "%40",
                windowId: "@40",
                sessionName: "work",
                roomID: roomID,
                paneUUID: paneUUID,
                serverID: "srv-1",
                pluginID: "claude-code",
                sessionID: sessionA,
                processRuntimeID: "p1",
                state: .doneWorking(summary: "A done"),
                windowName: "Agent",
                projectPath: "/tmp/work"
            )
            initialPane.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: windowUUID, paneID: paneUUID)
            coordinator.windowManager.setPaneStatesForPreview([initialPane])

            var prepareAttempt = 0
            var closeCalled = false
            let request = TmuxCloseArchiveRequest(
                kind: .window,
                target: initialPane.stableWindowId,
                serverID: "srv-1",
                runtimeID: "@40",
                identity: windowUUID,
                skipArchive: false,
                archiveNote: "Note for A"
            )

            // Drift on BOTH attempts -> must abort BEFORE staging or calling closeOperation!
            await #expect(throws: ArchivedAgentLaunchError.self) {
                try await coordinator.handleArchiveGuardedClose(
                    request,
                    prepareRecordsOverride: { _, _ in
                        prepareAttempt += 1
                        let nextSession = prepareAttempt == 1 ? sessionB : sessionC
                        var mutated = initialPane
                        mutated.claudeSessionID = nextSession
                        coordinator.windowManager.setPaneStatesForPreview([mutated])
                        return [
                            ArchivedAgentRecord(
                                summary: ArchivedAgentTabSummary(
                                    id: UUID(),
                                    roomID: roomID,
                                    roomName: "work",
                                    pluginID: "claude-code",
                                    sessionID: sessionA,
                                    title: "Stale A",
                                    projectPath: "/tmp/work",
                                    archivedAt: Date(),
                                    lastActiveAt: Date()
                                ),
                                descriptor: AgentResumeDescriptor(
                                    pluginID: "claude-code",
                                    sessionID: sessionA,
                                    projectPath: "/tmp/work",
                                    configurationRoot: "/tmp/.claude",
                                    usesDefaultConfiguration: true,
                                    automaticResumeUnavailableReason: nil
                                )
                            ),
                        ]
                    },
                    closeOperation: { beforePhysicalClose in
                        try beforePhysicalClose()
                        closeCalled = true
                    }
                )
            }
            #expect(prepareAttempt == 2)
            #expect(!closeCalled)
            #expect(coordinator.archivedAgents.list(roomID: roomID).entries.isEmpty)
            #expect(!coordinator.archivedAgents.hasPendingRecoveryTransactions)
            #expect(!coordinator.archivedAgentTracker.hasExplicitCloseInFlight)

            // Drift only on attempt 1, then stable on attempt 2 -> re-prepares latest session and commits cleanly!
            var secondRunAttempt = 0
            let sessionD = UUID().uuidString
            try await coordinator.handleArchiveGuardedClose(
                request,
                prepareRecordsOverride: { panes, _ in
                    secondRunAttempt += 1
                    if secondRunAttempt == 1 {
                        var mutated = initialPane
                        mutated.claudeSessionID = sessionD
                        coordinator.windowManager.setPaneStatesForPreview([mutated])
                    }
                    let currentSession = panes.first?.claudeSessionID ?? sessionD
                    return [
                        ArchivedAgentRecord(
                            summary: ArchivedAgentTabSummary(
                                id: UUID(),
                                roomID: roomID,
                                roomName: "work",
                                pluginID: "claude-code",
                                sessionID: currentSession,
                                title: "Captured \(currentSession)",
                                projectPath: "/tmp/work",
                                archivedAt: Date(),
                                lastActiveAt: Date()
                            ),
                            descriptor: AgentResumeDescriptor(
                                pluginID: "claude-code",
                                sessionID: currentSession,
                                projectPath: "/tmp/work",
                                configurationRoot: "/tmp/.claude",
                                usesDefaultConfiguration: true,
                                automaticResumeUnavailableReason: nil
                            )
                        ),
                    ]
                },
                closeOperation: { beforePhysicalClose in
                    try beforePhysicalClose()
                    closeCalled = true
                }
            )
            #expect(secondRunAttempt == 2)
            #expect(closeCalled)
            let archived = coordinator.archivedAgents.list(roomID: roomID).entries
            #expect(archived.count == 1)
            #expect(archived.first?.sessionID == sessionD)
        }
    }

    @Test("Close without Archiving (skipArchive: true) succeeds even when archive storage is unreadable")
    func skipArchiveRetrySucceedsWhenArchiveStoreIsUnreadable() async throws {
        let corruptStorage = ArchivedAgentStorageClient(
            load: { Data("{ corrupt json".utf8) },
            save: { _ in }
        )
        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = corruptStorage
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()
            #expect(coordinator.archivedAgents.isArchiveUnreadable)

            let roomID = UUID()
            let paneUUID = UUID()
            let sessionID = UUID().uuidString
            let pane = makePaneState(
                paneId: "%41",
                windowId: "@41",
                sessionName: "corrupt-room",
                roomID: roomID,
                paneUUID: paneUUID,
                pluginID: "claude-code",
                sessionID: sessionID
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            let descriptor = AgentResumeDescriptor(
                pluginID: "claude-code",
                sessionID: sessionID,
                projectPath: "/tmp/repo",
                configurationRoot: "/tmp/.claude",
                usesDefaultConfiguration: true,
                automaticResumeUnavailableReason: nil
            )
            coordinator.archivedAgentTracker.observeLivePane(pane, descriptor: descriptor)

            var closeCalls = 0
            let defaultRequest = TmuxCloseArchiveRequest(
                kind: .session,
                target: "corrupt-room",
                serverID: "srv-1",
                runtimeID: nil,
                identity: roomID,
                skipArchive: false,
                archiveNote: nil
            )
            await #expect(throws: ArchivedAgentStore.StoreError.self) {
                try await coordinator.handleArchiveGuardedClose(defaultRequest) { beforePhysicalClose in
                    try beforePhysicalClose()
                    closeCalls += 1
                }
            }
            #expect(closeCalls == 0)

            let skipRequest = TmuxCloseArchiveRequest(
                kind: .session,
                target: "corrupt-room",
                serverID: "srv-1",
                runtimeID: nil,
                identity: roomID,
                skipArchive: true,
                archiveNote: nil
            )
            try await coordinator.handleArchiveGuardedClose(skipRequest) { beforePhysicalClose in
                try beforePhysicalClose()
                closeCalls += 1
            }
            #expect(closeCalls == 1)
            #expect(!coordinator.archivedAgentTracker.hasExplicitCloseInFlight)
        }
    }

    // MARK: - Review Round 2 Regression Coverage (#1, #2, #4, #7, #9/#10, #15)

    @Test("Pi large-image user message archives cleanly while large custom-only Pi file is still filtered as empty")
    func piLargeImageUserMessageAndSiblingOversizedTranscript() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("archived-pi-large-img-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let largePayload = String(repeating: "A", count: 3 * 1_024 * 1_024)

        // 1. Pi session whose ONLY user message contains a 3 MiB base64 image + small assistant reply.
        let imageSessionID = UUID().uuidString
        let imageFile = tempDir.appendingPathComponent("session_\(imageSessionID).jsonl")
        let imageJSONL = """
        {"type":"session","version":3,"id":"\(imageSessionID)","cwd":"/tmp/pi-img"}
        {"type":"message","id":"m1","message":{"role":"user","content":[{"type":"image","data":"\(largePayload)"}]}}
        {"type":"message","id":"m2","message":{"role":"assistant","content":[{"type":"text","text":"Analyzed the 3 MiB screenshot."}]}}
        """
        try imageJSONL.write(to: imageFile, atomically: true, encoding: .utf8)

        let imgPreview = try #require(PiPluginCore.extractArchivePreview(fromPath: imageFile.path, expectedID: imageSessionID))
        #expect(imgPreview.hasUserMessage)
        #expect(imgPreview.lastReply == "Analyzed the 3 MiB screenshot.")

        // 2. Sorted-key JSON layout where `"role":"user"` and `"type":"message"` appear at the END of the 3 MiB line.
        let sortedSessionID = UUID().uuidString
        let sortedFile = tempDir.appendingPathComponent("session_\(sortedSessionID).jsonl")
        let sortedJSONL = """
        {"cwd":"/tmp/pi-img","id":"\(sortedSessionID)","type":"session","version":3}
        {"id":"m1","message":{"content":[{"data":"\(largePayload)","type":"image"}],"role":"user"},"type":"message"}
        """
        try sortedJSONL.write(to: sortedFile, atomically: true, encoding: .utf8)
        let sortedPreview = try #require(PiPluginCore.extractArchivePreview(fromPath: sortedFile.path, expectedID: sortedSessionID))
        #expect(sortedPreview.hasUserMessage)

        // 3. Large > 3 MiB Pi file containing ONLY session header + custom entries -> STILL filtered as empty!
        let customOnlyID = UUID().uuidString
        let customOnlyFile = tempDir.appendingPathComponent("session_\(customOnlyID).jsonl")
        let customOnlyJSONL = """
        {"type":"session","version":3,"id":"\(customOnlyID)","cwd":"/tmp/pi-img"}
        {"type":"custom","customType":"ctrlx.padding","data":"\(largePayload)"}
        """
        try customOnlyJSONL.write(to: customOnlyFile, atomically: true, encoding: .utf8)
        let customPreview = try #require(PiPluginCore.extractArchivePreview(fromPath: customOnlyFile.path, expectedID: customOnlyID))
        #expect(!customPreview.hasUserMessage)

        // 4. Pi turn 1 with text + 3 MiB image (both text-before-image and text-after-image) + turn 2 "continue"
        //    must preserve "fix-invoice-form" as firstPrompt rather than letting "continue" impersonate turn 1.
        let textBeforeImgID = UUID().uuidString
        let textBeforeImgFile = tempDir.appendingPathComponent("session_\(textBeforeImgID).jsonl")
        let textBeforeImgJSONL = """
        {"type":"session","version":3,"id":"\(textBeforeImgID)","cwd":"/tmp/pi-img"}
        {"type":"message","id":"m1","message":{"role":"user","content":[{"type":"text","text":"fix-invoice-form"},{"type":"image","data":"\(largePayload)"}]}}
        {"type":"message","id":"m2","message":{"role":"assistant","content":[{"type":"text","text":"Working on it."}]}}
        {"type":"message","id":"m3","message":{"role":"user","content":"continue"}}
        """
        try textBeforeImgJSONL.write(to: textBeforeImgFile, atomically: true, encoding: .utf8)
        let textBeforePreview = try #require(PiPluginCore.extractArchivePreview(fromPath: textBeforeImgFile.path, expectedID: textBeforeImgID))
        #expect(textBeforePreview.hasUserMessage)
        #expect(textBeforePreview.firstPrompt == "fix-invoice-form")

        let textAfterImgID = UUID().uuidString
        let textAfterImgFile = tempDir.appendingPathComponent("session_\(textAfterImgID).jsonl")
        let textAfterImgJSONL = """
        {"type":"session","version":3,"id":"\(textAfterImgID)","cwd":"/tmp/pi-img"}
        {"type":"message","id":"m1","message":{"role":"user","content":[{"type":"image","data":"\(largePayload)"},{"type":"text","text":"fix-invoice-form"}]}}
        {"type":"message","id":"m2","message":{"role":"user","content":"continue"}}
        """
        try textAfterImgJSONL.write(to: textAfterImgFile, atomically: true, encoding: .utf8)
        let textAfterPreview = try #require(PiPluginCore.extractArchivePreview(fromPath: textAfterImgFile.path, expectedID: textAfterImgID))
        #expect(textAfterPreview.hasUserMessage)
        #expect(textAfterPreview.firstPrompt == "fix-invoice-form")

        // 5. Pure image-only turn 1 (no text) followed by turn 2 "continue": turn 2 must NEVER impersonate firstPrompt!
        let pureImgTurn1ID = UUID().uuidString
        let pureImgTurn1File = tempDir.appendingPathComponent("session_\(pureImgTurn1ID).jsonl")
        let pureImgTurn1JSONL = """
        {"type":"session","version":3,"id":"\(pureImgTurn1ID)","cwd":"/tmp/pi-img"}
        {"type":"message","id":"m1","message":{"role":"user","content":[{"type":"image","data":"\(largePayload)"}]}}
        {"type":"message","id":"m2","message":{"role":"user","content":"continue"}}
        """
        try pureImgTurn1JSONL.write(to: pureImgTurn1File, atomically: true, encoding: .utf8)
        let pureImgPreview = try #require(PiPluginCore.extractArchivePreview(fromPath: pureImgTurn1File.path, expectedID: pureImgTurn1ID))
        #expect(pureImgPreview.hasUserMessage)
        #expect(pureImgPreview.firstPrompt == nil)

        // 6. Sibling ArchivedAgentCaptureTracker.extractTranscriptPreview with oversized base64-image user line + follow-up turn.
        let siblingFile = tempDir.appendingPathComponent("sibling.jsonl")
        let siblingJSONL = """
        {"role":"user","text":"fix-invoice-form","image":"\(largePayload)"}
        {"role":"assistant","text":"Done analyzing"}
        {"role":"user","text":"continue"}
        """
        try siblingJSONL.write(to: siblingFile, atomically: true, encoding: .utf8)
        let source = AgentChatSource(path: siblingFile.path, root: tempDir.path, projectionVersion: 1) { data in
            guard
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                let role = obj["role"], let text = obj["text"] else { return nil }
            return role == "user" ? AgentChatRecord(input: text, parts: []) : AgentChatRecord(input: nil, parts: [.reply(text)])
        }
        let siblingPreview = try ArchivedAgentCaptureTracker.extractTranscriptPreview(from: source)
        #expect(siblingPreview.hasUserMessage)
        #expect(siblingPreview.firstPrompt == "fix-invoice-form")
        #expect(siblingPreview.lastReply == "Done analyzing")

        let siblingPureImageFile = tempDir.appendingPathComponent("sibling-pure-image.jsonl")
        let siblingPureImageJSONL = """
        {"role":"user","image":"\(largePayload)"}
        {"role":"user","text":"continue"}
        """
        try siblingPureImageJSONL.write(to: siblingPureImageFile, atomically: true, encoding: .utf8)
        let pureSource = AgentChatSource(path: siblingPureImageFile.path, root: tempDir.path, projectionVersion: 1) { data in
            guard
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                let role = obj["role"], let text = obj["text"] else { return nil }
            return role == "user" ? AgentChatRecord(input: text, parts: []) : AgentChatRecord(input: nil, parts: [.reply(text)])
        }
        let siblingPurePreview = try ArchivedAgentCaptureTracker.extractTranscriptPreview(from: pureSource)
        #expect(siblingPurePreview.hasUserMessage)
        #expect(siblingPurePreview.firstPrompt == nil)
    }

    @Test("OpenCode archive preview streams stdout in O(1) memory, preserves exact part boundaries, filters synthetic/ignored, and rejects malformed exports")
    func openCodeArchivePreviewUsesRealBoundedProcessRunner() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("archived-oc-bounded-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let rootSessionID = "ses_rootbounded123"
        let childSessionID = "ses_childbounded456"
        let emptySessionID = "ses_emptybounded789"
        let syntheticOnlyID = "ses_synthonly12345"
        let syntheticTailID = "ses_synthtail12345"
        let ignoredOnlyID = "ses_ignored123456"
        let bracesIgnoredID = "ses_bracesign12345"
        let bracesSyntheticID = "ses_bracessyn12345"
        let typeTextOrderID = "ses_typetext123456"
        let synthThenRealID = "ses_synthreal12345"
        let synthTailThenRealID = "ses_synthtailreal1"
        let real100kThenSynthID = "ses_real100ksynth1"
        let truncatedBrokenID = "ses_truncbroken123"
        let exportFailureID = "ses_exportfail1234"
        let fakeCLI = tempDir.appendingPathComponent("fake-opencode.sh")
        // Emits > 2.4 MiB JSON exports to genuinely exercise ProcessRunner.liveValue.runStreamingCancellable!
        let script = """
        #!/bin/sh
        if [ "$1" = "export" ] && [ "$2" = "--pure" ]; then
          sid="$3"
          if [ "$sid" = "\(rootSessionID)" ]; then
            printf '{"info":{"id":"%s","directory":"/tmp/oc-proj","parentID":null},"messages":[{"info":{"role":"user"},"parts":[{"type":"text","text":"Analyze massive output"}]},{"info":{"role":"assistant"},"parts":[{"type":"text","text":"' "$sid"
            python3 -c 'import sys; sys.stdout.write("X" * 2600000)'
            printf '"}]},{"info":{"role":"assistant"},"parts":[{"type":"text","text":"Final bounded answer"}]}]}'
            exit 0
          elif [ "$sid" = "\(childSessionID)" ]; then
            printf '{"info":{"id":"%s","directory":"/tmp/oc-proj","parentID":"ses_parent001"},"messages":[{"info":{"role":"user"},"parts":[{"type":"text","text":"Subagent task"}]},{"info":{"role":"assistant"},"parts":[{"type":"text","text":"' "$sid"
            python3 -c 'import sys; sys.stdout.write("Y" * 2600000)'
            printf '"}]}]}'
            exit 0
          elif [ "$sid" = "\(emptySessionID)" ]; then
            printf '{"info":{"id":"%s","directory":"/tmp/oc-proj","parentID":null},"messages":[' "$sid"
            python3 -c 'import sys; sys.stdout.write(" " * 2600000)'
            printf ']}'
            exit 0
          elif [ "$sid" = "\(syntheticOnlyID)" ]; then
            printf '{"info":{"id":"%s","directory":"/tmp/oc-proj","parentID":null},"messages":[{"info":{"role":"user"},"parts":[{"type":"text","synthetic":true,"text":"Synthetic preface"}]},{"info":{"role":"assistant"},"parts":[{"type":"text","text":"' "$sid"
            python3 -c 'import sys; sys.stdout.write("S" * 2600000)'
            printf '"}]}]}'
            exit 0
          elif [ "$sid" = "\(syntheticTailID)" ]; then
            printf '{"info":{"id":"%s","directory":"/tmp/oc-proj","parentID":null},"messages":[{"info":{"role":"user"},"parts":[{"type":"text","text":"' "$sid"
            python3 -c 'import sys; sys.stdout.write("Z" * 2600000)'
            printf '","synthetic":true}]}]}'
            exit 0
          elif [ "$sid" = "\(ignoredOnlyID)" ]; then
            printf '{"info":{"id":"%s","directory":"/tmp/oc-proj","parentID":null},"messages":[{"info":{"role":"user"},"parts":[{"type":"text","ignored":true,"text":"Ignored instruction"}]},{"info":{"role":"assistant"},"parts":[{"type":"text","text":"' "$sid"
            python3 -c 'import sys; sys.stdout.write("I" * 2600000)'
            printf '"}]}]}'
            exit 0
          elif [ "$sid" = "\(bracesIgnoredID)" ]; then
            printf '{"info":{"id":"%s","directory":"/tmp/oc-proj","parentID":null},"messages":[{"info":{"role":"user"},"parts":[{"type":"text","text":"' "$sid"
            python3 -c 'import sys; sys.stdout.write("B" * 2500000 + " function f() { return { a: 1 }; } " + "B" * 100000)'
            printf '","ignored":true}]}]}'
            exit 0
          elif [ "$sid" = "\(bracesSyntheticID)" ]; then
            printf '{"info":{"id":"%s","directory":"/tmp/oc-proj","parentID":null},"messages":[{"info":{"role":"user"},"parts":[{"type":"text","text":"' "$sid"
            python3 -c 'import sys; sys.stdout.write("C" * 2500000 + " function f() {} " + "C" * 100000)'
            printf '","synthetic":true}]}]}'
            exit 0
          elif [ "$sid" = "\(typeTextOrderID)" ]; then
            printf '{"info":{"id":"%s","directory":"/tmp/oc-proj","parentID":null},"messages":[{"info":{"role":"user"},"parts":[{"type":"text","text":"%s' "$sid" 'Fix invoice parser in function f() {} with \\"synthetic\\":true literal '
            python3 -c 'import sys; sys.stdout.write("P" * 2600000)'
            printf '"}]}]}'
            exit 0
          elif [ "$sid" = "\(synthThenRealID)" ]; then
            printf '{"info":{"id":"%s","directory":"/tmp/oc-proj","parentID":null},"messages":[{"info":{"id":"msg_u1","role":"user"},"parts":[{"messageID":"msg_u1","type":"text","synthetic":true,"text":"' "$sid"
            python3 -c 'import sys; sys.stdout.write("M" * 2600000)'
            printf '"},{"messageID":"msg_u1","type":"text","text":"fix invoice"}]}]}'
            exit 0
          elif [ "$sid" = "\(synthTailThenRealID)" ]; then
            printf '{"info":{"id":"%s","directory":"/tmp/oc-proj","parentID":null},"messages":[{"info":{"id":"msg_u2","role":"user"},"parts":[{"messageID":"msg_u2","type":"text","text":"' "$sid"
            python3 -c 'import sys; sys.stdout.write("N" * 2600000)'
            printf '","synthetic":true},{"messageID":"msg_u2","type":"text","text":"fix invoice after tail synthetic"}]}]}'
            exit 0
          elif [ "$sid" = "\(real100kThenSynthID)" ]; then
            printf '{"info":{"id":"%s","directory":"/tmp/oc-proj","parentID":null},"messages":[{"info":{"id":"msg_u3","role":"user"},"parts":[{"type":"text","text":"Fix 100KB invoice ' "$sid"
            python3 -c 'import sys; sys.stdout.write("R" * 100000)'
            printf '"},{"type":"text","text":"'
            python3 -c 'import sys; sys.stdout.write("S" * 2600000)'
            printf '","synthetic":true}]}]}'
            exit 0
          elif [ "$sid" = "\(truncatedBrokenID)" ]; then
            printf '{"info":{"id":"%s","directory":"/tmp/oc-proj","parentID":null},"messages":[{"info":{"role":"user"},"parts":[{"type":"text","text":"cut mid stream' "$sid"
            exit 0
          elif [ "$sid" = "\(exportFailureID)" ]; then
            printf 'database locked\n' >&2
            exit 1
          fi
        fi
        exit 1
        """
        try script.write(to: fakeCLI, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCLI.path)

        let openCodeCore = OpenCodePluginCore(sidecar: EchoPluginCore())
        let invocation = AgentResumeInvocation(executable: fakeCLI.path, arguments: [])

        try await withDependencies {
            $0[ProcessRunner.self] = .liveValue
            $0[LoginShellPath.self] = LoginShellPath(resolve: { "/usr/bin:/bin" })
            $0.continuousClock = ContinuousClock()
        } operation: {
            // 1. Multi-MB root session -> recognized as non-empty AND extracts both firstPrompt and lastReply!
            let rootPreview = try #require(try await openCodeCore.archivePreview(sessionID: rootSessionID, invocation: invocation))
            #expect(rootPreview.hasUserMessage)
            #expect(rootPreview.firstPrompt == "Analyze massive output")
            #expect(rootPreview.lastReply == "Final bounded answer")

            // 2. Multi-MB child subagent session -> structurally rejected (nil, does NOT throw)!
            let childPreview = try await openCodeCore.archivePreview(sessionID: childSessionID, invocation: invocation)
            #expect(childPreview == nil)

            // 3. Multi-MB empty session (messages: []) -> hasUserMessage == false!
            let emptyPreview = try #require(try await openCodeCore.archivePreview(sessionID: emptySessionID, invocation: invocation))
            #expect(!emptyPreview.hasUserMessage)

            // 4. Multi-MB synthetic-only user messages (head or tail flag) -> filtered out!
            let syntheticOnly = try #require(try await openCodeCore.archivePreview(sessionID: syntheticOnlyID, invocation: invocation))
            #expect(!syntheticOnly.hasUserMessage)
            #expect(syntheticOnly.firstPrompt == nil)

            let syntheticTail = try #require(try await openCodeCore.archivePreview(sessionID: syntheticTailID, invocation: invocation))
            #expect(!syntheticTail.hasUserMessage)
            #expect(syntheticTail.firstPrompt == nil)

            // 5. Multi-MB ignored-only user message -> filtered out!
            let ignoredOnly = try #require(try await openCodeCore.archivePreview(sessionID: ignoredOnlyID, invocation: invocation))
            #expect(!ignoredOnly.hasUserMessage)

            // 6. Multi-MB user message containing `function f() {}` with trailing `ignored`/`synthetic` -> still filtered out!
            let bracesIgnored = try #require(try await openCodeCore.archivePreview(sessionID: bracesIgnoredID, invocation: invocation))
            #expect(!bracesIgnored.hasUserMessage)
            #expect(bracesIgnored.firstPrompt == nil)

            let bracesSynthetic = try #require(try await openCodeCore.archivePreview(sessionID: bracesSyntheticID, invocation: invocation))
            #expect(!bracesSynthetic.hasUserMessage)
            #expect(bracesSynthetic.firstPrompt == nil)

            // 7. Oversized real user message with `"type":"text","text":"..."` key order + embedded braces + literal `"synthetic":true`
            //    must NOT be filtered AND must extract the decoded prompt prefix!
            let typeTextOrder = try #require(try await openCodeCore.archivePreview(sessionID: typeTextOrderID, invocation: invocation))
            #expect(typeTextOrder.hasUserMessage)
            #expect(typeTextOrder.firstPrompt?.hasPrefix("Fix invoice parser in function f() {} with \"synthetic\":true literal") == true)

            // 8. Oversized 2.6 MB synthetic part followed by a real visible sibling part in the same user message
            //    (whether `synthetic: true` appears in head or tail) MUST still extract the real prompt!
            let synthThenReal = try #require(try await openCodeCore.archivePreview(sessionID: synthThenRealID, invocation: invocation))
            #expect(synthThenReal.hasUserMessage)
            #expect(synthThenReal.firstPrompt == "fix invoice")

            let synthTailThenReal = try #require(try await openCodeCore.archivePreview(sessionID: synthTailThenRealID, invocation: invocation))
            #expect(synthTailThenReal.hasUserMessage)
            #expect(synthTailThenReal.firstPrompt == "fix invoice after tail synthetic")

            // 9. Exact Round 6 finding #15: ~100 KiB real user part followed by 2.6 MiB trailing-synthetic part
            //    in the SAME user message MUST NOT let part 2's `synthetic: true` cancel part 1's real prompt!
            let real100kThenSynth = try #require(try await openCodeCore.archivePreview(sessionID: real100kThenSynthID, invocation: invocation))
            #expect(real100kThenSynth.hasUserMessage)
            #expect(real100kThenSynth.firstPrompt?.hasPrefix("Fix 100KB invoice ") == true)

            // 10. Truncated/unclosed JSON stream MUST fail closed (throw) rather than silently returning empty!
            await #expect(throws: Error.self) {
                _ = try await openCodeCore.archivePreview(sessionID: truncatedBrokenID, invocation: invocation)
            }

            // 11. Non-zero export exit throws instead of silently collapsing to nil!
            await #expect(throws: Error.self) {
                _ = try await openCodeCore.archivePreview(sessionID: exportFailureID, invocation: invocation)
            }

            // 12. Streaming chunk boundaries: arbitrary 7-byte splits across UTF-8 Chinese, `\uD83D\uDE00` surrogate pairs,
            //     and reversed key order (`messages` before `info`, `parts` before `info`).
            let reversedJSON = Data(
                #"{"messages":[{"parts":[{"text":"修复发票 \uD83D\uDE00","type":"text"}],"info":{"role":"user"}},{"parts":[{"text":"已完成","type":"text"}],"info":{"role":"assistant"}}],"info":{"directory":"/tmp/oc","id":"ses_chunked123","parentID":null}}"#.utf8
            )
            var chunkScanner = OpenCodePluginCore.ArchiveExportStreamScanner(expectedID: "ses_chunked123")
            var offset = reversedJSON.startIndex
            while offset < reversedJSON.endIndex {
                let end = reversedJSON.index(offset, offsetBy: 7, limitedBy: reversedJSON.endIndex) ?? reversedJSON.endIndex
                chunkScanner.feed(reversedJSON[offset..<end])
                offset = end
            }
            if case let .preview(chunkedPreview) = chunkScanner.finish() {
                #expect(chunkedPreview.hasUserMessage)
                #expect(chunkedPreview.firstPrompt == "修复发票 😀")
                #expect(chunkedPreview.lastReply == "已完成")
            } else {
                Issue.record("Expected valid streamed preview across 7-byte chunk boundaries")
            }

            // 13. Strict schema type checks on recognized fields (matching JSONDecoder) while preserving unknown extensions:
            let invalidSchemas: [String] = [
                #"{"info":{"id":"ses_bad1","directory":"/tmp/oc"},"messages":{}}"#,
                #"{"info":{"id":"ses_bad1","directory":"/tmp/oc"},"messages":["not-an-object"]}"#,
                #"{"info":{"id":"ses_bad1","directory":"/tmp/oc"},"messages":[{"info":{"role":"user"},"parts":{}}]}"#,
                #"{"info":{"id":"ses_bad1","directory":"/tmp/oc"},"messages":[{"info":{"role":"user"},"parts":["not-an-object"]}]}"#,
                #"{"info":{"id":"ses_bad1","directory":"/tmp/oc"},"messages":[{"info":{"role":"user"},"parts":[{"type":"text","text":"x","synthetic":"true"}]}]}"#,
                #"{"info":{"id":"ses_bad1","directory":"/tmp/oc"},"messages":[{"info":{"role":"user"},"parts":[{"type":"text","text":"x","ignored":1}]}]}"#,
                #"{"info":{"id":"ses_bad1","directory":"/tmp/oc"},"messages":[{"info":"user","parts":[]}]}"#,
                #"{"info":{"id":"ses_bad1","directory":"/tmp/oc"},"messages":[{"info":{"role":123},"parts":[]}]}"#,
                #"{"info":{"id":"ses_bad1","directory":"/tmp/oc"},"messages":[{"info":{"role":"user"},"parts":[{"type":"text","text":123}]}]}"#,
            ]
            for invalid in invalidSchemas {
                var badScanner = OpenCodePluginCore.ArchiveExportStreamScanner(expectedID: "ses_bad1")
                badScanner.feed(Data(invalid.utf8))
                #expect(badScanner.finish() == .invalid)
            }

            // Preserved paths: valid empty array, null optional fields, and unknown extension fields parse cleanly!
            let validEmptyWithExtensions = Data(
                #"{"version":2,"extra":{"nested":[1,true,null]},"info":{"id":"ses_ok1","directory":"/tmp/oc","parentID":null,"time":{"created":1}},"messages":[]}"#.utf8
            )
            var okEmptyScanner = OpenCodePluginCore.ArchiveExportStreamScanner(expectedID: "ses_ok1")
            okEmptyScanner.feed(validEmptyWithExtensions)
            #expect(okEmptyScanner.finish() == .preview(.init(hasUserMessage: false, firstPrompt: nil, lastReply: nil)))

            let validMessageWithExtensions = Data(
                #"{"info":{"id":"ses_ok2","directory":"/tmp/oc","slug":"demo"},"messages":[{"meta":{"tokens":42},"info":{"id":"m1","role":"user","cost":0.01},"parts":[{"type":"text","text":"Ship fix","synthetic":null,"ignored":null,"state":{"status":"done"}}]},{"info":{"role":"assistant"},"parts":null}]}"#.utf8
            )
            var okMsgScanner = OpenCodePluginCore.ArchiveExportStreamScanner(expectedID: "ses_ok2")
            okMsgScanner.feed(validMessageWithExtensions)
            #expect(okMsgScanner.finish() == .preview(.init(hasUserMessage: true, firstPrompt: "Ship fix", lastReply: nil)))
        }
    }

    @Test("Close guard aborts before physical kill when session drifts during close-lock wait after archive preparation")
    func closeGuardDetectsDriftInsideCloseOperationBeforePhysicalKill() async throws {
        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()
            let roomID = UUID()
            let windowUUID = UUID()
            let paneUUID = UUID()
            let sessionA = UUID().uuidString
            let sessionB = UUID().uuidString

            var initialPane = makePaneState(
                paneId: "%45",
                windowId: "@45",
                sessionName: "work",
                roomID: roomID,
                paneUUID: paneUUID,
                pluginID: "claude-code",
                sessionID: sessionA
            )
            initialPane.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: windowUUID, paneID: paneUUID)
            coordinator.windowManager.setPaneStatesForPreview([initialPane])

            let request = TmuxCloseArchiveRequest(
                kind: .window,
                target: initialPane.stableWindowId,
                serverID: "srv-1",
                runtimeID: "@45",
                identity: windowUUID,
                skipArchive: false,
                archiveNote: "Close A"
            )

            // Simulate drift occurring AFTER prepareArchiveRecords succeeded, right inside the recovery lock wait!
            var physicalKillCount = 0
            var lockWaitAttempt = 0
            try await coordinator.handleArchiveGuardedClose(
                request,
                prepareRecordsOverride: { panes, note in
                    let currentSession = panes.first?.claudeSessionID ?? sessionA
                    return [
                        ArchivedAgentRecord(
                            summary: ArchivedAgentTabSummary(
                                id: UUID(),
                                roomID: roomID,
                                roomName: "work",
                                pluginID: "claude-code",
                                sessionID: currentSession,
                                title: "Session \(currentSession)",
                                projectPath: "/tmp/repo",
                                note: note,
                                archivedAt: Date(),
                                lastActiveAt: Date()
                            ),
                            descriptor: AgentResumeDescriptor(
                                pluginID: "claude-code",
                                sessionID: currentSession,
                                projectPath: "/tmp/repo",
                                configurationRoot: "/tmp/.claude",
                                usesDefaultConfiguration: true,
                                automaticResumeUnavailableReason: nil
                            )
                        ),
                    ]
                },
                closeOperation: { beforePhysicalClose in
                    lockWaitAttempt += 1
                    if lockWaitAttempt == 1 {
                        // Session switched A -> B while waiting for workspace recovery lock!
                        var drifted = initialPane
                        drifted.claudeSessionID = sessionB
                        coordinator.windowManager.setPaneStatesForPreview([drifted])
                    }
                    try beforePhysicalClose()
                    physicalKillCount += 1
                }
            )

            // Attempt 1 threw inside beforePhysicalClose BEFORE physicalKillCount incremented; attempt 2 captured B and killed once!
            #expect(lockWaitAttempt == 2)
            #expect(physicalKillCount == 1)
            let archived = coordinator.archivedAgents.list(roomID: roomID).entries
            #expect(archived.count == 1)
            #expect(archived.first?.sessionID == sessionB)
            #expect(!coordinator.archivedAgents.hasPendingRecoveryTransactions)
        }
    }

    @Test("Pending Resume reservation clears after grace when pane drops to bare shell, while keeping dedup if agent process is running")
    func pendingResumedPaneEvaluationHandlesCrashToShellAndLiveBoot() {
        let roomID = UUID()
        let identity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: UUID(), paneID: UUID())
        let pending = ArchivedAgentLaunchResult(roomID: roomID, roomName: "work", windowID: "@1", paneID: "%1")
        let liveInfo = PaneInfo(
            paneId: "%1",
            target: "work:1.0",
            sessionName: "work",
            windowIndex: 1,
            tmuxWindowId: "@1",
            paneIndex: 0,
            command: "zsh",
            currentPath: "/tmp/work",
            width: 120,
            height: 40,
            isActive: true,
            windowName: "Agent",
            workspaceIdentity: identity
        )

        // 1. Bare shell within startup grace (< 2s): preserves rapid double-click dedup.
        let withinGrace = AppCoordinator.evaluatePendingResumedPane(
            pending: pending,
            liveInfo: liveInfo,
            state: nil,
            tracked: nil,
            detectedPluginID: nil,
            detectionAvailable: true,
            expectedPluginID: "claude-code",
            expectedSessionID: "sess-1",
            elapsed: .milliseconds(500)
        )
        #expect(withinGrace?.paneID == "%1")

        // 2. Bare shell past startup grace (>= 2s, CLI crashed before reporting sessionID): releases reservation!
        let crashedShell = AppCoordinator.evaluatePendingResumedPane(
            pending: pending,
            liveInfo: liveInfo,
            state: nil,
            tracked: nil,
            detectedPluginID: nil,
            detectionAvailable: true,
            expectedPluginID: "claude-code",
            expectedSessionID: "sess-1",
            elapsed: .seconds(3)
        )
        #expect(crashedShell == nil)

        // 3. Expected agent process is actively detected even past grace (slow boot before hook): keeps dedup!
        let stillBooting = AppCoordinator.evaluatePendingResumedPane(
            pending: pending,
            liveInfo: liveInfo,
            state: nil,
            tracked: nil,
            detectedPluginID: "claude-code",
            detectionAvailable: true,
            expectedPluginID: "claude-code",
            expectedSessionID: "sess-1",
            elapsed: .seconds(10)
        )
        #expect(stillBooting?.paneID == "%1")

        // 4. Different agent plugin running in the same pane: releases reservation!
        let differentPlugin = AppCoordinator.evaluatePendingResumedPane(
            pending: pending,
            liveInfo: liveInfo,
            state: nil,
            tracked: nil,
            detectedPluginID: "codex",
            detectionAvailable: true,
            expectedPluginID: "claude-code",
            expectedSessionID: "sess-1",
            elapsed: .milliseconds(500)
        )
        #expect(differentPlugin == nil)

        // 5. Process detection unavailable (`detectionAvailable == false`) past startup grace:
        //    fail-closed (preserve dedup reservation rather than launching a duplicate process!).
        let detectionUnavailable = AppCoordinator.evaluatePendingResumedPane(
            pending: pending,
            liveInfo: liveInfo,
            state: nil,
            tracked: nil,
            detectedPluginID: nil,
            detectionAvailable: false,
            expectedPluginID: "claude-code",
            expectedSessionID: "sess-1",
            elapsed: .seconds(10)
        )
        #expect(detectionUnavailable?.paneID == "%1")

        // 6. Detection unavailable, but live PaneState already reports a different plugin -> releases reservation!
        let replacedPluginState = makePaneState(
            paneId: "%1",
            windowId: "@1",
            sessionName: "work",
            roomID: roomID,
            paneUUID: identity.paneID,
            pluginID: "codex",
            sessionID: nil
        )
        let replacedWhileBlind = AppCoordinator.evaluatePendingResumedPane(
            pending: pending,
            liveInfo: liveInfo,
            state: replacedPluginState,
            tracked: nil,
            detectedPluginID: nil,
            detectionAvailable: false,
            expectedPluginID: "claude-code",
            expectedSessionID: "sess-1",
            elapsed: .seconds(10)
        )
        #expect(replacedWhileBlind == nil)
    }

    @Test("Non-authoritative empty snapshot defers natural-exit candidates and reconciles on the next authoritative snapshot")
    func nonAuthoritativeSnapshotSuppressesNaturalExitArchive() async {
        await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()
            #expect(!coordinator.tmuxService.hasAuthoritativePaneSnapshot)

            let roomID = UUID()
            let survivingPaneUUID = UUID()
            let exitedPaneUUID = UUID()
            let survivingSessionID = UUID().uuidString
            let exitedSessionID = UUID().uuidString
            let survivingPane = makePaneState(
                paneId: "%49",
                windowId: "@49",
                sessionName: "live-room",
                roomID: roomID,
                paneUUID: survivingPaneUUID,
                pluginID: "claude-code",
                sessionID: survivingSessionID
            )
            let exitedPane = makePaneState(
                paneId: "%50",
                windowId: "@50",
                sessionName: "live-room",
                roomID: roomID,
                paneUUID: exitedPaneUUID,
                pluginID: "claude-code",
                sessionID: exitedSessionID
            )
            coordinator.archivedAgentTracker.observeLivePane(
                survivingPane,
                descriptor: AgentResumeDescriptor(
                    pluginID: "claude-code",
                    sessionID: survivingSessionID,
                    projectPath: "/tmp/repo",
                    configurationRoot: "/tmp/.claude",
                    usesDefaultConfiguration: true,
                    automaticResumeUnavailableReason: nil
                )
            )
            coordinator.archivedAgentTracker.observeLivePane(
                exitedPane,
                descriptor: AgentResumeDescriptor(
                    pluginID: "claude-code",
                    sessionID: exitedSessionID,
                    projectPath: "/tmp/repo",
                    configurationRoot: "/tmp/.claude",
                    usesDefaultConfiguration: true,
                    automaticResumeUnavailableReason: nil
                )
            )

            // 1. Non-authoritative prune: neither pane is archived yet, both stay tracked and deferred.
            coordinator.handleNaturallyPrunedPanesForArchive([survivingPane, exitedPane])
            try? await Task.sleep(for: .milliseconds(50))

            #expect(coordinator.archivedAgents.list(roomID: roomID).entries.isEmpty)
            #expect(coordinator.archivedAgentTracker.trackedSession(forPane: survivingPaneUUID)?.sessionID == survivingSessionID)
            #expect(coordinator.archivedAgentTracker.trackedSession(forPane: exitedPaneUUID)?.sessionID == exitedSessionID)
            #expect(coordinator.deferredNaturalExitPaneIDs == Set([survivingPaneUUID, exitedPaneUUID]))

            // 2. Authoritative recovery arrives with ONLY `survivingPane` alive:
            //    `survivingPane` stays tracked without a ghost archive, while `exitedPane` is compensated and archived!
            let survivingInfo = PaneInfo(
                paneId: "%49",
                target: "live-room:1.0",
                sessionName: "live-room",
                windowIndex: 1,
                tmuxWindowId: "@49",
                paneIndex: 0,
                command: "claude",
                currentPath: "/tmp/repo",
                width: 120,
                height: 40,
                isActive: true,
                windowName: "Agent",
                workspaceIdentity: survivingPane.workspaceIdentity
            )
            coordinator.reconcileDeferredNaturalExits(livePanes: [survivingInfo], isAuthoritative: true)
            try? await Task.sleep(for: .milliseconds(80))

            #expect(coordinator.deferredNaturalExitPaneIDs.isEmpty)
            #expect(coordinator.archivedAgentTracker.trackedSession(forPane: survivingPaneUUID)?.sessionID == survivingSessionID)
            #expect(coordinator.archivedAgentTracker.trackedSession(forPane: exitedPaneUUID) == nil)
            let archived = coordinator.archivedAgents.list(roomID: roomID).entries
            #expect(archived.count == 1)
            #expect(archived.first?.sessionID == exitedSessionID)
        }
    }

    @Test("PendingArchivedLaunchTarget enforces Host, Room UUID, and exact Pane membership before matching delayed snapshots")
    func pendingArchivedLaunchTargetMatching() {
        let roomA = UUID()
        let roomB = UUID()
        let target = PendingArchivedLaunchTarget(
            hostID: "host-1",
            roomID: roomA,
            roomName: "work",
            windowID: "@9",
            paneID: "%9",
            hostConnectionEpoch: UUID()
        )

        let siblingPaneInSameWindow = makePaneState(paneId: "%1", windowId: "@9", sessionName: "work", roomID: roomA)
        let matchingPane = makePaneState(paneId: "%9", windowId: "@9", sessionName: "work", roomID: roomA)
        let sameNameOtherRoomPane = makePaneState(paneId: "%9", windowId: "@9", sessionName: "work", roomID: roomB)
        let otherPane = makePaneState(paneId: "%10", windowId: "@10", sessionName: "work", roomID: roomA)

        #expect(target.matches(pane: matchingPane, hostID: "host-1"))
        #expect(!target.matches(pane: matchingPane, hostID: "host-2"))
        #expect(!target.matches(pane: matchingPane, hostID: nil))
        #expect(!target.matches(pane: sameNameOtherRoomPane, hostID: "host-1"))
        #expect(!target.matches(pane: otherPane, hostID: "host-1"))

        // Window already exists with matching stableId `@9` and Room UUID, but target split pane `%9` has NOT arrived yet -> MUST NOT match!
        let missingTargetPaneWindow = TmuxWindow(
            id: "work:1",
            sessionName: "work",
            windowIndex: 1,
            windowName: "Agent",
            windowLayout: "",
            isWindowActive: true,
            panes: [siblingPaneInSameWindow]
        )
        let matchingWindow = TmuxWindow(
            id: "work:1",
            sessionName: "work",
            windowIndex: 1,
            windowName: "Agent",
            windowLayout: "",
            isWindowActive: true,
            panes: [siblingPaneInSameWindow, matchingPane]
        )
        let wrongRoomWindow = TmuxWindow(
            id: "work:1",
            sessionName: "work",
            windowIndex: 1,
            windowName: "Agent",
            windowLayout: "",
            isWindowActive: true,
            panes: [sameNameOtherRoomPane]
        )

        #expect(!target.matches(window: missingTargetPaneWindow, hostID: "host-1"))
        #expect(target.matches(window: matchingWindow, hostID: "host-1"))
        #expect(!target.matches(window: matchingWindow, hostID: "host-2"))
        #expect(!target.matches(window: wrongRoomWindow, hostID: "host-1"))

        // Preserved path: when paneID is empty, windowID + roomID matching still succeeds.
        let windowOnlyTarget = PendingArchivedLaunchTarget(
            hostID: "host-1",
            roomID: roomA,
            roomName: "work",
            windowID: "@9",
            paneID: "",
            hostConnectionEpoch: UUID()
        )
        #expect(windowOnlyTarget.matches(window: missingTargetPaneWindow, hostID: "host-1"))
    }

    // MARK: - Review Round 3 Regression Coverage (#4, #16, #17)

    @Test("skipArchive syncs newly added split panes inside beforePhysicalClose and releases panes that moved out")
    func skipArchiveSyncsNewlyAddedSplitPaneBeforePhysicalKill() async throws {
        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()
            let roomID = UUID()
            let windowUUID = UUID()
            let initialPaneUUID = UUID()
            let joinedPaneUUID = UUID()
            let movedOutPaneUUID = UUID()

            var pane1 = makePaneState(
                paneId: "%60",
                windowId: "@60",
                sessionName: "work",
                roomID: roomID,
                paneUUID: initialPaneUUID,
                pluginID: "claude-code",
                sessionID: UUID().uuidString
            )
            pane1.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: windowUUID, paneID: initialPaneUUID)

            var movedOutPane = makePaneState(
                paneId: "%61",
                windowId: "@60",
                sessionName: "work",
                roomID: roomID,
                paneUUID: movedOutPaneUUID,
                pluginID: "claude-code",
                sessionID: UUID().uuidString
            )
            movedOutPane.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: windowUUID, paneID: movedOutPaneUUID)

            var joinedPane = makePaneState(
                paneId: "%62",
                windowId: "@60",
                sessionName: "work",
                roomID: roomID,
                paneUUID: joinedPaneUUID,
                pluginID: "claude-code",
                sessionID: UUID().uuidString
            )
            joinedPane.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: windowUUID, paneID: joinedPaneUUID)

            coordinator.windowManager.setPaneStatesForPreview([pane1, movedOutPane])
            coordinator.archivedAgentTracker.observeLivePane(pane1)
            coordinator.archivedAgentTracker.observeLivePane(movedOutPane)
            coordinator.archivedAgentTracker.observeLivePane(joinedPane)

            let request = TmuxCloseArchiveRequest(
                kind: .window,
                target: pane1.stableWindowId,
                serverID: "srv-1",
                runtimeID: "@60",
                identity: windowUUID,
                skipArchive: true,
                archiveNote: nil
            )

            try await coordinator.handleArchiveGuardedClose(request) { beforePhysicalClose in
                // During close lock wait: `movedOutPane` moved to another window, `joinedPane` split into `@60`.
                var relocated = movedOutPane
                relocated.tmuxWindowId = "@99"
                relocated.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: UUID(), paneID: movedOutPaneUUID)
                coordinator.windowManager.setPaneStatesForPreview([pane1, joinedPane, relocated])
                try beforePhysicalClose()
            }

            // Both `pane1` and late-joining `joinedPane` must be marked skip-archive so natural-exit prune cannot archive them!
            #expect(!coordinator.archivedAgentTracker.hasExplicitCloseInFlight)
            #expect(!coordinator.archivedAgentTracker.consumeNaturalExitEligibility(for: initialPaneUUID))
            #expect(!coordinator.archivedAgentTracker.consumeNaturalExitEligibility(for: joinedPaneUUID))
            #expect(coordinator.archivedAgentTracker.trackedSession(forPane: initialPaneUUID) == nil)
            #expect(coordinator.archivedAgentTracker.trackedSession(forPane: joinedPaneUUID) == nil)
            // Surviving pane that moved out before physical kill keeps its tracker state and natural-exit eligibility!
            #expect(coordinator.archivedAgentTracker.trackedSession(forPane: movedOutPaneUUID) != nil)
            #expect(coordinator.archivedAgentTracker.consumeNaturalExitEligibility(for: movedOutPaneUUID))
        }
    }

    @Test("Close guard retries and archives when an empty idle session gains first-turn evidence during close lock wait, without false retries for disk-enriched idle tabs")
    func closeGuardDetectsNewlyEmergedConversationEvidenceBeforePhysicalKill() async throws {
        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()
            let roomID = UUID()
            let windowUUID = UUID()
            let paneUUID = UUID()
            let sessionID = UUID().uuidString

            // Part A: empty `.idle` pane starts with NO conversation evidence, then receives a first turn while waiting for the close lock.
            var idlePane = makePaneState(
                paneId: "%70",
                windowId: "@70",
                sessionName: "work",
                roomID: roomID,
                paneUUID: paneUUID,
                pluginID: "claude-code",
                sessionID: sessionID,
                processRuntimeID: "p70",
                state: .idle
            )
            idlePane.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: windowUUID, paneID: paneUUID)
            coordinator.windowManager.setPaneStatesForPreview([idlePane])
            let descriptor = AgentResumeDescriptor(
                pluginID: "claude-code",
                sessionID: sessionID,
                projectPath: "/tmp/repo",
                configurationRoot: "/tmp/.claude",
                usesDefaultConfiguration: true,
                automaticResumeUnavailableReason: nil
            )
            coordinator.archivedAgentTracker.observeLivePane(idlePane, descriptor: descriptor)
            #expect(coordinator.archivedAgentTracker.trackedSession(forPane: paneUUID)?.hasConversationEvidence == false)

            let request = TmuxCloseArchiveRequest(
                kind: .window,
                target: idlePane.stableWindowId,
                serverID: "srv-1",
                runtimeID: "@70",
                identity: windowUUID,
                skipArchive: false,
                archiveNote: "Keep first turn"
            )

            var prepareCalls = 0
            var lockAttempts = 0
            var physicalKills = 0
            try await coordinator.handleArchiveGuardedClose(
                request,
                prepareRecordsOverride: { panes, note in
                    prepareCalls += 1
                    guard let current = panes.first, ArchivedAgentCaptureTracker.hasImmediateEvidence(in: current) else {
                        return []
                    }
                    return [
                        ArchivedAgentRecord(
                            summary: ArchivedAgentTabSummary(
                                id: UUID(),
                                roomID: roomID,
                                roomName: "work",
                                pluginID: "claude-code",
                                sessionID: sessionID,
                                title: "First turn captured",
                                projectPath: "/tmp/repo",
                                note: note,
                                archivedAt: Date(),
                                lastActiveAt: Date()
                            ),
                            descriptor: descriptor
                        ),
                    ]
                },
                closeOperation: { beforePhysicalClose in
                    lockAttempts += 1
                    if lockAttempts == 1 {
                        // Same pane, plugin, sessionID, and processRuntimeID — ONLY conversation evidence transitioned to `.working`!
                        var working = idlePane
                        working.agentSession?.state = .working
                        coordinator.windowManager.setPaneStatesForPreview([working])
                        coordinator.archivedAgentTracker.observeLivePane(working, descriptor: descriptor)
                    }
                    try beforePhysicalClose()
                    physicalKills += 1
                }
            )

            #expect(prepareCalls == 2)
            #expect(lockAttempts == 2)
            #expect(physicalKills == 1)
            let archived = coordinator.archivedAgents.list(roomID: roomID).entries
            #expect(archived.count == 1)
            #expect(archived.first?.sessionID == sessionID)
            #expect(archived.first?.note == "Keep first turn")

            // Part B (preserved path): resumed `.idle` pane whose disk transcript enrichment populates
            // `hasConversationEvidence = true` AND produces a record closes cleanly in 1 attempt (zero false retry).
            let pane2UUID = UUID()
            let window2UUID = UUID()
            let resumedSessionID = UUID().uuidString
            var resumedIdle = makePaneState(
                paneId: "%71",
                windowId: "@71",
                sessionName: "work",
                roomID: roomID,
                paneUUID: pane2UUID,
                pluginID: "pi",
                sessionID: resumedSessionID,
                processRuntimeID: "p71",
                state: .idle
            )
            resumedIdle.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: window2UUID, paneID: pane2UUID)
            coordinator.windowManager.setPaneStatesForPreview([resumedIdle])
            let piDescriptor = AgentResumeDescriptor(
                pluginID: "pi",
                sessionID: resumedSessionID,
                projectPath: "/tmp/repo",
                configurationRoot: "/tmp/.pi",
                usesDefaultConfiguration: true,
                automaticResumeUnavailableReason: nil
            )
            coordinator.archivedAgentTracker.observeLivePane(resumedIdle, descriptor: piDescriptor)

            var resumedPrepareCalls = 0
            try await coordinator.handleArchiveGuardedClose(
                TmuxCloseArchiveRequest(
                    kind: .window,
                    target: resumedIdle.stableWindowId,
                    serverID: "srv-1",
                    runtimeID: "@71",
                    identity: window2UUID,
                    skipArchive: false,
                    archiveNote: nil
                ),
                prepareRecordsOverride: { _, _ in
                    resumedPrepareCalls += 1
                    // Simulates disk enrichment marking `hasConversationEvidence = true` during preparation.
                    coordinator.archivedAgentTracker.updatePreviews(
                        firstPrompt: "Resumed Pi prompt",
                        lastReply: nil,
                        hasConversationEvidence: true,
                        forPane: pane2UUID,
                        pluginID: "pi",
                        sessionID: resumedSessionID
                    )
                    return [
                        ArchivedAgentRecord(
                            summary: ArchivedAgentTabSummary(
                                id: UUID(),
                                roomID: roomID,
                                roomName: "work",
                                pluginID: "pi",
                                sessionID: resumedSessionID,
                                title: "Resumed Pi",
                                projectPath: "/tmp/repo",
                                archivedAt: Date(),
                                lastActiveAt: Date()
                            ),
                            descriptor: piDescriptor
                        ),
                    ]
                },
                closeOperation: { beforePhysicalClose in
                    try beforePhysicalClose()
                }
            )
            #expect(resumedPrepareCalls == 1)
        }
    }

    @Test("Close guard enforces explicit-close preparation budget (keeps tab open on timeout) and prepares multi-split panes concurrently")
    func closeGuardEnforcesPreparationBudgetAndPreparesSplitPanesConcurrently() async throws {
        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()
            let roomID = UUID()
            let windowUUID = UUID()

            // Part A: slow preparation exceeding explicit-close budget cancels cleanly and keeps the tab open (closeCalls == 0).
            let slowPaneUUID = UUID()
            let slowSessionID = UUID().uuidString
            var slowPane = makePaneState(
                paneId: "%80",
                windowId: "@80",
                sessionName: "work",
                roomID: roomID,
                paneUUID: slowPaneUUID,
                pluginID: "opencode",
                sessionID: slowSessionID
            )
            slowPane.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: windowUUID, paneID: slowPaneUUID)
            coordinator.windowManager.setPaneStatesForPreview([slowPane])

            var closeCalls = 0
            let prepareCancelled = LockIsolated(false)
            let timeoutRequest = TmuxCloseArchiveRequest(
                kind: .window,
                target: slowPane.stableWindowId,
                serverID: "srv-1",
                runtimeID: "@80",
                identity: windowUUID,
                skipArchive: false,
                archiveNote: nil
            )
            await #expect(throws: ArchivedAgentLaunchError.self) {
                try await coordinator.handleArchiveGuardedClose(
                    timeoutRequest,
                    preparationBudget: .milliseconds(120),
                    prepareRecordsOverride: { _, _ in
                        do {
                            try await Task.sleep(for: .seconds(5))
                        } catch {
                            prepareCancelled.setValue(true)
                            throw error
                        }
                        return []
                    },
                    closeOperation: { beforePhysicalClose in
                        try beforePhysicalClose()
                        closeCalls += 1
                    }
                )
            }
            try? await Task.sleep(for: .milliseconds(30))
            #expect(closeCalls == 0)
            #expect(prepareCancelled.value)
            #expect(!coordinator.archivedAgentTracker.hasExplicitCloseInFlight)
            #expect(!coordinator.archivedAgents.hasPendingRecoveryTransactions)
            #expect(coordinator.archivedAgents.list(roomID: roomID).entries.isEmpty)

            // Part B: 3 split panes each taking 120ms run concurrently via `prepareArchiveRecords`
            // and finish well inside a 260ms budget (serial would exceed 360ms!).
            let splitPanes: [PaneState] = (0..<3).map { index in
                let pUUID = UUID()
                let sid = UUID().uuidString
                var pane = makePaneState(
                    paneId: "%8\(index + 1)",
                    windowId: "@81",
                    sessionName: "work",
                    roomID: roomID,
                    paneUUID: pUUID,
                    pluginID: "claude-code",
                    sessionID: sid
                )
                pane.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: UUID(), paneID: pUUID)
                coordinator.archivedAgentTracker.observeLivePane(
                    pane,
                    descriptor: AgentResumeDescriptor(
                        pluginID: "claude-code",
                        sessionID: sid,
                        projectPath: "/tmp/repo",
                        configurationRoot: "/tmp/.claude",
                        usesDefaultConfiguration: true,
                        automaticResumeUnavailableReason: nil
                    )
                )
                return pane
            }

            let start = ContinuousClock.now
            let concurrentRecords = try await coordinator.prepareArchiveRecords(
                for: splitPanes,
                archiveNote: "Shared split note",
                enrichOverride: { tracked in
                    try? await Task.sleep(for: .milliseconds(120))
                    var updated = tracked
                    updated.firstPromptPreview = "Prompt for \(tracked.sessionID)"
                    return updated
                }
            )
            let elapsed = ContinuousClock.now - start
            #expect(concurrentRecords.count == 3)
            #expect(concurrentRecords.allSatisfy { $0.summary.note == "Shared split note" })
            #expect(elapsed < .milliseconds(280))
        }
    }

    // MARK: - Review Round 4 Regression Coverage (#16 descriptor arrival, #17 lock-wait budget, #18 export timeout)

    @Test("Close guard retries and archives when a recovery descriptor arrives during close lock wait for an already-evidenced session")
    func closeGuardDetectsDescriptorArrivalDuringLockWait() async throws {
        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()
            let roomID = UUID()
            let windowUUID = UUID()
            let paneUUID = UUID()
            let sessionID = UUID().uuidString

            // Pane ALREADY has live conversation evidence (`.doneWorking`), but initially lacks a recovery descriptor.
            var activePane = makePaneState(
                paneId: "%90",
                windowId: "@90",
                sessionName: "work",
                roomID: roomID,
                paneUUID: paneUUID,
                pluginID: "claude-code",
                sessionID: sessionID,
                processRuntimeID: "p90",
                state: .doneWorking(summary: "Completed task")
            )
            activePane.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: windowUUID, paneID: paneUUID)
            coordinator.windowManager.setPaneStatesForPreview([activePane])
            coordinator.archivedAgentTracker.observeLivePane(activePane, descriptor: nil)
            #expect(coordinator.archivedAgentTracker.trackedSession(forPane: paneUUID)?.hasConversationEvidence == true)
            #expect(coordinator.archivedAgentTracker.trackedSession(forPane: paneUUID)?.descriptor == nil)

            let arrivedDescriptor = AgentResumeDescriptor(
                pluginID: "claude-code",
                sessionID: sessionID,
                projectPath: "/tmp/repo",
                configurationRoot: "/tmp/.claude",
                usesDefaultConfiguration: true,
                automaticResumeUnavailableReason: nil
            )
            let request = TmuxCloseArchiveRequest(
                kind: .window,
                target: activePane.stableWindowId,
                serverID: "srv-1",
                runtimeID: "@90",
                identity: windowUUID,
                skipArchive: false,
                archiveNote: "Must not drop"
            )

            var prepareCalls = 0
            var lockAttempts = 0
            var physicalKills = 0
            try await coordinator.handleArchiveGuardedClose(
                request,
                prepareRecordsOverride: { _, note in
                    prepareCalls += 1
                    guard let tracked = coordinator.archivedAgentTracker.trackedSession(forPane: paneUUID), tracked.descriptor != nil else {
                        return []
                    }
                    return try [
                        #require(coordinator.archivedAgentTracker.makeRecord(
                            from: tracked,
                            archiveNote: note,
                            archivedAt: Date(),
                            canResume: true,
                            canFork: true
                        )),
                    ]
                },
                closeOperation: { beforePhysicalClose in
                    lockAttempts += 1
                    if lockAttempts == 1 {
                        // Checkpoint completes during lock wait and populates `descriptor` without changing pane/session fingerprint!
                        coordinator.archivedAgentTracker.observeLivePane(activePane, descriptor: arrivedDescriptor)
                    }
                    try beforePhysicalClose()
                    physicalKills += 1
                }
            )

            #expect(prepareCalls == 2)
            #expect(lockAttempts == 2)
            #expect(physicalKills == 1)
            let archived = coordinator.archivedAgents.list(roomID: roomID).entries
            #expect(archived.count == 1)
            #expect(archived.first?.sessionID == sessionID)
            #expect(archived.first?.note == "Must not drop")
        }
    }

    @Test("OpenCode export timeout aborts explicit close for unconfirmed idle session while active sessions and natural exit degrade safely")
    func openCodeExportTimeoutAbortsUnconfirmedExplicitCloseButPreservesConfirmedAndNaturalExit() async throws {
        let openCodeCore = OpenCodePluginCore(sidecar: EchoPluginCore())
        let roomID = UUID()
        let windowUUID = UUID()
        let idlePaneUUID = UUID()
        let activePaneUUID = UUID()
        let idleSessionID = "ses_idletimeout1234"
        let activeSessionID = "ses_activetimeout12"

        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].runStreamingCancellable = { _, _, _, _, _, _ in
                throw NSError(domain: "ProcessRunner", code: 1, userInfo: [NSLocalizedDescriptionKey: "opencode export timed out"])
            }
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()

            // 1. Resumed `.idle` OpenCode session whose eligibility is unconfirmed in memory:
            //    timeout MUST abort explicit close and keep the tab open (`closeCalls == 0`)!
            var idlePane = makePaneState(
                paneId: "%91",
                windowId: "@91",
                sessionName: "work",
                roomID: roomID,
                paneUUID: idlePaneUUID,
                pluginID: "opencode",
                sessionID: idleSessionID,
                state: .idle
            )
            idlePane.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: windowUUID, paneID: idlePaneUUID)
            let idleDescriptor = AgentResumeDescriptor(
                pluginID: "opencode",
                sessionID: idleSessionID,
                projectPath: "/tmp/repo",
                configurationRoot: "/tmp/.opencode",
                usesDefaultConfiguration: true,
                automaticResumeUnavailableReason: nil
            )
            coordinator.windowManager.setPaneStatesForPreview([idlePane])
            coordinator.archivedAgentTracker.observeLivePane(idlePane, descriptor: idleDescriptor)

            var closeCalls = 0
            let idleRequest = TmuxCloseArchiveRequest(
                kind: .window,
                target: idlePane.stableWindowId,
                serverID: "srv-1",
                runtimeID: "@91",
                identity: windowUUID,
                skipArchive: false,
                archiveNote: "Important note"
            )
            await #expect(throws: ArchivedAgentLaunchError.self) {
                try await coordinator.handleArchiveGuardedClose(
                    idleRequest,
                    prepareRecordsOverride: { panes, note in
                        try await coordinator.prepareArchiveRecords(
                            for: panes,
                            archiveNote: note,
                            enrichOverride: { tracked in
                                try await coordinator.enrichTrackedSessionWithTranscriptPreview(
                                    tracked,
                                    failOnUnconfirmedError: true,
                                    previewProviderOverride: openCodeCore
                                )
                            }
                        )
                    },
                    closeOperation: { beforePhysicalClose in
                        try beforePhysicalClose()
                        closeCalls += 1
                    }
                )
            }
            #expect(closeCalls == 0)
            #expect(!coordinator.archivedAgentTracker.hasExplicitCloseInFlight)
            #expect(!coordinator.archivedAgents.hasPendingRecoveryTransactions)

            // 2. Preserved path: natural exit (`failOnUnconfirmedError: false`) degrades safely without throwing.
            let idleTracked = try #require(coordinator.archivedAgentTracker.trackedSession(forPane: idlePaneUUID))
            let naturalResult = try await coordinator.enrichTrackedSessionWithTranscriptPreview(
                idleTracked,
                failOnUnconfirmedError: false,
                previewProviderOverride: openCodeCore
            )
            #expect(!naturalResult.hasConversationEvidence)

            // 3. Preserved path: active OpenCode session ALREADY has live conversation evidence ->
            //    export timeout degrades gracefully and still archives the session with its note!
            let activeWindowUUID = UUID()
            var activePane = makePaneState(
                paneId: "%92",
                windowId: "@92",
                sessionName: "work",
                roomID: roomID,
                paneUUID: activePaneUUID,
                pluginID: "opencode",
                sessionID: activeSessionID,
                state: .doneWorking(summary: "Live reply")
            )
            activePane.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: activeWindowUUID, paneID: activePaneUUID)
            let activeDescriptor = AgentResumeDescriptor(
                pluginID: "opencode",
                sessionID: activeSessionID,
                projectPath: "/tmp/repo",
                configurationRoot: "/tmp/.opencode",
                usesDefaultConfiguration: true,
                automaticResumeUnavailableReason: nil
            )
            coordinator.windowManager.setPaneStatesForPreview([activePane])
            coordinator.archivedAgentTracker.observeLivePane(activePane, descriptor: activeDescriptor)

            try await coordinator.handleArchiveGuardedClose(
                TmuxCloseArchiveRequest(
                    kind: .window,
                    target: activePane.stableWindowId,
                    serverID: "srv-1",
                    runtimeID: "@92",
                    identity: activeWindowUUID,
                    skipArchive: false,
                    archiveNote: "Keep active OpenCode"
                ),
                prepareRecordsOverride: { panes, note in
                    try await coordinator.prepareArchiveRecords(
                        for: panes,
                        archiveNote: note,
                        enrichOverride: { tracked in
                            try await coordinator.enrichTrackedSessionWithTranscriptPreview(
                                tracked,
                                failOnUnconfirmedError: true,
                                previewProviderOverride: openCodeCore
                            )
                        }
                    )
                },
                closeOperation: { beforePhysicalClose in
                    try beforePhysicalClose()
                    closeCalls += 1
                }
            )
            #expect(closeCalls == 1)
            let archived = coordinator.archivedAgents.list(roomID: roomID).entries
            #expect(archived.count == 1)
            #expect(archived.first?.sessionID == activeSessionID)
            #expect(archived.first?.note == "Keep active OpenCode")
        }
    }

    @Test("Unified close deadline aborts slow recovery-lock waits before physical kill (archive and skipArchive) without cancelling post-kill checkpoints")
    func closeGuardEnforcesUnifiedDeadlineAcrossLockWaitWithoutCancellingPhysicalKill() async throws {
        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()
            let roomID = UUID()
            let windowUUID = UUID()
            let paneUUID = UUID()
            let sessionID = UUID().uuidString

            var pane = makePaneState(
                paneId: "%95",
                windowId: "@95",
                sessionName: "work",
                roomID: roomID,
                paneUUID: paneUUID,
                pluginID: "claude-code",
                sessionID: sessionID
            )
            pane.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: windowUUID, paneID: paneUUID)
            let descriptor = AgentResumeDescriptor(
                pluginID: "claude-code",
                sessionID: sessionID,
                projectPath: "/tmp/repo",
                configurationRoot: "/tmp/.claude",
                usesDefaultConfiguration: true,
                automaticResumeUnavailableReason: nil
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            coordinator.archivedAgentTracker.observeLivePane(pane, descriptor: descriptor)

            let archiveRequest = TmuxCloseArchiveRequest(
                kind: .window,
                target: pane.stableWindowId,
                serverID: "srv-1",
                runtimeID: "@95",
                identity: windowUUID,
                skipArchive: false,
                archiveNote: "Lock-wait test"
            )

            // Part A: prepare succeeds quickly, then recovery lock wait exceeds unified deadline ->
            //         aborts BEFORE staging or physical kill!
            var physicalKills = 0
            let lockWaitCancelled = LockIsolated(false)
            await #expect(throws: ArchivedAgentLaunchError.self) {
                try await coordinator.handleArchiveGuardedClose(
                    archiveRequest,
                    preparationBudget: .milliseconds(120),
                    prepareRecordsOverride: { _, note in
                        let tracked = try #require(coordinator.archivedAgentTracker.trackedSession(forPane: paneUUID))
                        return try [
                            #require(coordinator.archivedAgentTracker.makeRecord(
                                from: tracked,
                                archiveNote: note,
                                archivedAt: Date(),
                                canResume: true,
                                canFork: true
                            )),
                        ]
                    },
                    closeOperation: { beforePhysicalClose in
                        do {
                            try await Task.sleep(for: .seconds(5))
                        } catch {
                            lockWaitCancelled.setValue(true)
                            throw error
                        }
                        try beforePhysicalClose()
                        physicalKills += 1
                    }
                )
            }
            try? await Task.sleep(for: .milliseconds(30))
            #expect(lockWaitCancelled.value)
            #expect(physicalKills == 0)
            #expect(!coordinator.archivedAgentTracker.hasExplicitCloseInFlight)
            #expect(!coordinator.archivedAgents.hasPendingRecoveryTransactions)
            #expect(coordinator.archivedAgents.list(roomID: roomID).entries.isEmpty)

            // Part B (sibling `skipArchive: true`): blocked lock wait also times out before physical kill
            //         and restores natural-exit eligibility!
            let skipRequest = TmuxCloseArchiveRequest(
                kind: .window,
                target: pane.stableWindowId,
                serverID: "srv-1",
                runtimeID: "@95",
                identity: windowUUID,
                skipArchive: true,
                archiveNote: nil
            )
            await #expect(throws: ArchivedAgentLaunchError.self) {
                try await coordinator.handleArchiveGuardedClose(
                    skipRequest,
                    preparationBudget: .milliseconds(120),
                    closeOperation: { beforePhysicalClose in
                        try await Task.sleep(for: .seconds(5))
                        try beforePhysicalClose()
                        physicalKills += 1
                    }
                )
            }
            #expect(physicalKills == 0)
            #expect(!coordinator.archivedAgentTracker.hasExplicitCloseInFlight)
            #expect(coordinator.archivedAgentTracker.consumeNaturalExitEligibility(for: paneUUID))

            // Part C (preserved path): once `beforePhysicalClose` passes within budget and enters
            //         `tmux kill-*`, a slow post-kill checkpoint past the deadline MUST NOT cancel
            //         or roll back the staged archive!
            try await coordinator.handleArchiveGuardedClose(
                archiveRequest,
                preparationBudget: .milliseconds(120),
                prepareRecordsOverride: { _, note in
                    let tracked = try #require(coordinator.archivedAgentTracker.trackedSession(forPane: paneUUID))
                    return try [
                        #require(coordinator.archivedAgentTracker.makeRecord(
                            from: tracked,
                            archiveNote: note,
                            archivedAt: Date(),
                            canResume: true,
                            canFork: true
                        )),
                    ]
                },
                closeOperation: { beforePhysicalClose in
                    try beforePhysicalClose()
                    physicalKills += 1
                    // Simulates slow post-kill `checkpointWhileLocked()` outliving the original 120ms budget.
                    try await Task.sleep(for: .milliseconds(220))
                }
            )
            #expect(physicalKills == 1)
            #expect(!coordinator.archivedAgents.hasPendingRecoveryTransactions)
            let archived = coordinator.archivedAgents.list(roomID: roomID).entries
            #expect(archived.count == 1)
            #expect(archived.first?.sessionID == sessionID)
            #expect(archived.first?.note == "Lock-wait test")
        }
    }

    // MARK: - Review Round 5 Regression Coverage (#16 idle descriptor arrival, #18 Pi/ChatHistory location errors, #19 sibling task cancel)

    @Test("Close guard retries and archives a resumed idle session whose descriptor arrives during lock wait, while confirmed empty idle with descriptor closes in one pass")
    func closeGuardDetectsDescriptorArrivalForResumedIdleSession() async throws {
        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()
            let roomID = UUID()
            let windowUUID = UUID()
            let paneUUID = UUID()
            let sessionID = UUID().uuidString

            // Resumed `.idle` session: NO in-memory evidence yet AND initially missing descriptor!
            var idleResumed = makePaneState(
                paneId: "%96",
                windowId: "@96",
                sessionName: "work",
                roomID: roomID,
                paneUUID: paneUUID,
                pluginID: "pi",
                sessionID: sessionID,
                processRuntimeID: "p96",
                state: .idle
            )
            idleResumed.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: windowUUID, paneID: paneUUID)
            coordinator.windowManager.setPaneStatesForPreview([idleResumed])
            coordinator.archivedAgentTracker.observeLivePane(idleResumed, descriptor: nil)
            #expect(coordinator.archivedAgentTracker.trackedSession(forPane: paneUUID)?.hasConversationEvidence == false)
            #expect(coordinator.archivedAgentTracker.trackedSession(forPane: paneUUID)?.descriptor == nil)

            let arrivedDescriptor = AgentResumeDescriptor(
                pluginID: "pi",
                sessionID: sessionID,
                projectPath: "/tmp/repo",
                configurationRoot: "/tmp/.pi",
                usesDefaultConfiguration: true,
                automaticResumeUnavailableReason: nil
            )
            let request = TmuxCloseArchiveRequest(
                kind: .window,
                target: idleResumed.stableWindowId,
                serverID: "srv-1",
                runtimeID: "@96",
                identity: windowUUID,
                skipArchive: false,
                archiveNote: "Resumed idle note"
            )

            var prepareCalls = 0
            var lockAttempts = 0
            var physicalKills = 0
            try await coordinator.handleArchiveGuardedClose(
                request,
                prepareRecordsOverride: { _, note in
                    prepareCalls += 1
                    guard let tracked = coordinator.archivedAgentTracker.trackedSession(forPane: paneUUID), tracked.descriptor != nil else {
                        return []
                    }
                    // Once descriptor is present, disk history proves non-empty conversation!
                    coordinator.archivedAgentTracker.updatePreviews(
                        firstPrompt: "Loaded from Pi disk history",
                        lastReply: nil,
                        hasConversationEvidence: true,
                        forPane: paneUUID,
                        pluginID: "pi",
                        sessionID: sessionID
                    )
                    let updated = try #require(coordinator.archivedAgentTracker.trackedSession(forPane: paneUUID))
                    return try [
                        #require(coordinator.archivedAgentTracker.makeRecord(
                            from: updated,
                            archiveNote: note,
                            archivedAt: Date(),
                            canResume: true,
                            canFork: true
                        )),
                    ]
                },
                closeOperation: { beforePhysicalClose in
                    lockAttempts += 1
                    if lockAttempts == 1 {
                        // Checkpoint completes during lock wait and supplies `descriptor` for the still-`.idle` pane!
                        coordinator.archivedAgentTracker.observeLivePane(idleResumed, descriptor: arrivedDescriptor)
                    }
                    try beforePhysicalClose()
                    physicalKills += 1
                }
            )

            #expect(prepareCalls == 2)
            #expect(lockAttempts == 2)
            #expect(physicalKills == 1)
            let archived = coordinator.archivedAgents.list(roomID: roomID).entries
            #expect(archived.count == 1)
            #expect(archived.first?.sessionID == sessionID)
            #expect(archived.first?.firstPromptPreview == "Loaded from Pi disk history")
            #expect(archived.first?.note == "Resumed idle note")

            // Preserved path: brand-new empty `.idle` pane that ALREADY has a descriptor before prepare
            // closes cleanly in 1 pass with 0 records.
            let emptyPaneUUID = UUID()
            let emptyWindowUUID = UUID()
            let emptySessionID = UUID().uuidString
            var emptyPane = makePaneState(
                paneId: "%97",
                windowId: "@97",
                sessionName: "work",
                roomID: roomID,
                paneUUID: emptyPaneUUID,
                pluginID: "pi",
                sessionID: emptySessionID,
                processRuntimeID: "p97",
                state: .idle
            )
            emptyPane.workspaceIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: roomID, windowID: emptyWindowUUID, paneID: emptyPaneUUID)
            coordinator.windowManager.setPaneStatesForPreview([emptyPane])
            coordinator.archivedAgentTracker.observeLivePane(
                emptyPane,
                descriptor: AgentResumeDescriptor(
                    pluginID: "pi",
                    sessionID: emptySessionID,
                    projectPath: "/tmp/repo",
                    configurationRoot: "/tmp/.pi",
                    usesDefaultConfiguration: true,
                    automaticResumeUnavailableReason: nil
                )
            )
            var emptyPrepareCalls = 0
            try await coordinator.handleArchiveGuardedClose(
                TmuxCloseArchiveRequest(
                    kind: .window,
                    target: emptyPane.stableWindowId,
                    serverID: "srv-1",
                    runtimeID: "@97",
                    identity: emptyWindowUUID,
                    skipArchive: false,
                    archiveNote: nil
                ),
                prepareRecordsOverride: { _, _ in
                    emptyPrepareCalls += 1
                    return []
                },
                closeOperation: { beforePhysicalClose in
                    try beforePhysicalClose()
                }
            )
            #expect(emptyPrepareCalls == 1)
        }
    }

    @Test("Pi and AgentChatHistoryProviding abort explicit close on unreadable or ambiguous history while allowing confirmed historyMissing")
    func piAndChatHistoryDistinguishConfirmedMissingFromUnreadableOrAmbiguous() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("archived-history-errors-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Pi: missing session returns nil; duplicate files and unreadable directory THROW!
        let piCore = withDependencies {
            $0[PiSessionClient.self] = .liveValue
        } operation: {
            PiPluginCore(sidecar: EchoPluginCore())
        }

        let missingPiID = UUID().uuidString
        let cleanPiDir = tempDir.appendingPathComponent("pi-clean")
        try FileManager.default.createDirectory(at: cleanPiDir, withIntermediateDirectories: true)
        let missingResult = try await withDependencies {
            $0[PiSessionClient.self] = .liveValue
        } operation: {
            try await piCore.archivePreview(
                sessionID: missingPiID,
                invocation: AgentResumeInvocation(executable: "/usr/local/bin/pi", arguments: [], configurationRoots: ["PI_CODING_AGENT_SESSION_DIR": cleanPiDir.path])
            )
        }
        #expect(missingResult == nil)

        // Duplicate Pi files matching same session ID -> MUST THROW!
        let dupPiID = UUID().uuidString
        let dupPiDir = tempDir.appendingPathComponent("pi-dup")
        try FileManager.default.createDirectory(at: dupPiDir, withIntermediateDirectories: true)
        let dupContent = "{\"type\":\"session\",\"version\":3,\"id\":\"\(dupPiID)\",\"cwd\":\"/tmp/repo\"}\n"
        try dupContent.write(to: dupPiDir.appendingPathComponent("a_\(dupPiID).jsonl"), atomically: true, encoding: .utf8)
        try dupContent.write(to: dupPiDir.appendingPathComponent("b_\(dupPiID).jsonl"), atomically: true, encoding: .utf8)
        await #expect(throws: Error.self) {
            _ = try await withDependencies {
                $0[PiSessionClient.self] = .liveValue
            } operation: {
                try await piCore.archivePreview(
                    sessionID: dupPiID,
                    invocation: AgentResumeInvocation(executable: "/usr/local/bin/pi", arguments: [], configurationRoots: ["PI_CODING_AGENT_SESSION_DIR": dupPiDir.path])
                )
            }
        }

        // Unreadable Pi directory (regular file passed as session directory) -> MUST THROW!
        let notADir = tempDir.appendingPathComponent("not-a-dir")
        try Data("x".utf8).write(to: notADir)
        await #expect(throws: Error.self) {
            _ = try await withDependencies {
                $0[PiSessionClient.self] = .liveValue
            } operation: {
                try await piCore.archivePreview(
                    sessionID: missingPiID,
                    invocation: AgentResumeInvocation(executable: "/usr/local/bin/pi", arguments: [], configurationRoots: ["PI_CODING_AGENT_SESSION_DIR": notADir.path])
                )
            }
        }

        // 2. Codex / Claude `AgentChatHistoryProviding` via `enrichTrackedSessionWithTranscriptPreview`:
        //    - confirmed `.historyMissing` allows brand-new `.idle` close cleanly!
        //    - ambiguous/unreadable error (`reason == nil`) aborts explicit close with a skippable archive error!
        let roomID = UUID()
        let codexCore = CodexPluginCore(distribution: .codex)
        let missingCodexID = UUID().uuidString
        let ambiguousCodexID = UUID().uuidString

        let codexHomeMissing = tempDir.appendingPathComponent("codex-missing")
        try FileManager.default.createDirectory(at: codexHomeMissing.appendingPathComponent("sessions"), withIntermediateDirectories: true)

        let codexHomeDup = tempDir.appendingPathComponent("codex-dup")
        let sessionsDup = codexHomeDup.appendingPathComponent("sessions/2026/12/25")
        try FileManager.default.createDirectory(at: sessionsDup, withIntermediateDirectories: true)
        try Data("{\"type\":\"session_meta\"}\n".utf8).write(to: sessionsDup.appendingPathComponent("rollout-a-\(ambiguousCodexID).jsonl"))
        try Data("{\"type\":\"session_meta\"}\n".utf8).write(to: sessionsDup.appendingPathComponent("rollout-b-\(ambiguousCodexID).jsonl"))

        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentForkHistoryClient.self] = .liveValue
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()

            // A. Confirmed missing brand-new Codex `.idle` session -> does NOT throw!
            let missingPaneUUID = UUID()
            let missingPane = makePaneState(
                paneId: "%98",
                windowId: "@98",
                sessionName: "work",
                roomID: roomID,
                paneUUID: missingPaneUUID,
                pluginID: "codex",
                sessionID: missingCodexID,
                state: .idle
            )
            coordinator.archivedAgentTracker.observeLivePane(
                missingPane,
                descriptor: AgentResumeDescriptor(
                    pluginID: "codex",
                    sessionID: missingCodexID,
                    projectPath: "/tmp/repo",
                    configurationRoot: codexHomeMissing.path,
                    usesDefaultConfiguration: false,
                    automaticResumeUnavailableReason: nil
                )
            )
            let missingTracked = try #require(coordinator.archivedAgentTracker.trackedSession(forPane: missingPaneUUID))
            let missingEnriched = try await coordinator.enrichTrackedSessionWithTranscriptPreview(
                missingTracked,
                failOnUnconfirmedError: true,
                chatHistoryProviderOverride: codexCore
            )
            #expect(!missingEnriched.hasConversationEvidence)

            // B. Ambiguous duplicate Codex history files for unconfirmed `.idle` session ->
            //    throws skippable `ArchivedAgentLaunchError`!
            let dupPaneUUID = UUID()
            let dupPane = makePaneState(
                paneId: "%99",
                windowId: "@99",
                sessionName: "work",
                roomID: roomID,
                paneUUID: dupPaneUUID,
                pluginID: "codex",
                sessionID: ambiguousCodexID,
                state: .idle
            )
            coordinator.archivedAgentTracker.observeLivePane(
                dupPane,
                descriptor: AgentResumeDescriptor(
                    pluginID: "codex",
                    sessionID: ambiguousCodexID,
                    projectPath: "/tmp/repo",
                    configurationRoot: codexHomeDup.path,
                    usesDefaultConfiguration: false,
                    automaticResumeUnavailableReason: nil
                )
            )
            let dupTracked = try #require(coordinator.archivedAgentTracker.trackedSession(forPane: dupPaneUUID))
            do {
                _ = try await coordinator.enrichTrackedSessionWithTranscriptPreview(
                    dupTracked,
                    failOnUnconfirmedError: true,
                    chatHistoryProviderOverride: codexCore
                )
                Issue.record("Expected ambiguous Codex history error to abort explicit close")
            } catch {
                #expect(ArchivedAgentsWire.isSkippableArchiveCloseError(message: error.localizedDescription))
            }
        }
    }

    @Test("prepareArchiveRecords cancels remaining split-pane preparation tasks immediately when one split fails")
    func prepareArchiveRecordsCancelsSiblingTasksOnError() async {
        await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()
            let roomID = UUID()
            let failingPaneUUID = UUID()
            let siblingPaneUUID = UUID()
            let failingSessionID = "ses_failing123456"
            let siblingSessionID = UUID().uuidString

            let failingPane = makePaneState(
                paneId: "%101",
                windowId: "@101",
                sessionName: "work",
                roomID: roomID,
                paneUUID: failingPaneUUID,
                pluginID: "opencode",
                sessionID: failingSessionID,
                state: .idle
            )
            let siblingPane = makePaneState(
                paneId: "%102",
                windowId: "@101",
                sessionName: "work",
                roomID: roomID,
                paneUUID: siblingPaneUUID,
                pluginID: "pi",
                sessionID: siblingSessionID,
                state: .idle
            )
            coordinator.archivedAgentTracker.observeLivePane(
                failingPane,
                descriptor: AgentResumeDescriptor(
                    pluginID: "opencode",
                    sessionID: failingSessionID,
                    projectPath: "/tmp/repo",
                    configurationRoot: "/tmp/.opencode",
                    usesDefaultConfiguration: true,
                    automaticResumeUnavailableReason: nil
                )
            )
            coordinator.archivedAgentTracker.observeLivePane(
                siblingPane,
                descriptor: AgentResumeDescriptor(
                    pluginID: "pi",
                    sessionID: siblingSessionID,
                    projectPath: "/tmp/repo",
                    configurationRoot: "/tmp/.pi",
                    usesDefaultConfiguration: true,
                    automaticResumeUnavailableReason: nil
                )
            )

            // Test BOTH orderings: failing pane first AND failing pane second (while earlier pane is still blocked).
            for orderedPanes in [[failingPane, siblingPane], [siblingPane, failingPane]] {
                let siblingCancelled = LockIsolated(false)
                let start = ContinuousClock.now
                await #expect(throws: ArchivedAgentLaunchError.self) {
                    _ = try await coordinator.prepareArchiveRecords(
                        for: orderedPanes,
                        archiveNote: nil,
                        enrichOverride: { tracked in
                            if tracked.paneID == failingPaneUUID {
                                try await Task.sleep(for: .milliseconds(20))
                                throw ArchivedAgentLaunchError("Could not verify conversation history before closing: simulated failure")
                            }
                            do {
                                try await Task.sleep(for: .seconds(5))
                            } catch {
                                siblingCancelled.setValue(true)
                                throw error
                            }
                            return tracked
                        }
                    )
                }
                let elapsed = ContinuousClock.now - start
                try? await Task.sleep(for: .milliseconds(40))
                #expect(siblingCancelled.value)
                #expect(elapsed < .seconds(1))
            }
        }
    }

    // MARK: - Review Round 6 Regression Coverage (#18 Antigravity ENOENT vs EACCES)

    @Test("Antigravity distinguishes ENOENT historyMissing from EACCES parent directory access failure on explicit close")
    func antigravityDistinguishesENOENTFromPermissionDeniedOnExplicitClose() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("archived-agy-stat-\(UUID().uuidString)")
        let baseDir = tempDir.appendingPathComponent("antigravity-cli")
        let conversationsDir = baseDir.appendingPathComponent("conversations")
        let missingSessionID = UUID().uuidString.lowercased()
        let deniedSessionID = UUID().uuidString.lowercased()
        let missingLogsDir = baseDir.appendingPathComponent("brain/\(missingSessionID)/.system_generated/logs")
        let deniedLogsDir = baseDir.appendingPathComponent("brain/\(deniedSessionID)/.system_generated/logs")

        try FileManager.default.createDirectory(at: conversationsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: missingLogsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: deniedLogsDir, withIntermediateDirectories: true)
        try Data("SQLite format 3\0".utf8).write(to: conversationsDir.appendingPathComponent("\(missingSessionID).db"))
        try Data("SQLite format 3\0".utf8).write(to: conversationsDir.appendingPathComponent("\(deniedSessionID).db"))
        try Data().write(to: baseDir.appendingPathComponent("conversation_summaries.db"))
        try Data("{\"type\":\"USER_INPUT\"}\n".utf8).write(to: deniedLogsDir.appendingPathComponent("transcript.jsonl"))

        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: deniedLogsDir.path)
            try? FileManager.default.removeItem(at: tempDir)
        }

        // Remove read/traverse permissions on the denied session's parent logs directory (`EACCES`).
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: deniedLogsDir.path)

        let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore(), pluginVersion: "1.0.0")
        let roomID = UUID()

        try await withDependencies {
            $0[ArchivedAgentStorageClient.self] = .inMemory()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AntigravityTranscriptClient.self] = .liveValue
            $0.date.now = Date(timeIntervalSince1970: 1_766_000_000)
        } operation: {
            let coordinator = AppCoordinator()

            // 1. Confirmed ENOENT (brand-new `.idle` Antigravity tab whose transcript.jsonl does not exist yet):
            //    `locateLiveTranscript` tags `.historyMissing`, so explicit close proceeds cleanly without throwing.
            let missingPaneUUID = UUID()
            let missingPane = makePaneState(
                paneId: "%105",
                windowId: "@105",
                sessionName: "work",
                roomID: roomID,
                paneUUID: missingPaneUUID,
                pluginID: "antigravity",
                sessionID: missingSessionID,
                state: .idle
            )
            coordinator.archivedAgentTracker.observeLivePane(
                missingPane,
                descriptor: AgentResumeDescriptor(
                    pluginID: "antigravity",
                    sessionID: missingSessionID,
                    projectPath: "/tmp/repo",
                    configurationRoot: tempDir.path,
                    usesDefaultConfiguration: false,
                    automaticResumeUnavailableReason: nil
                )
            )
            let missingTracked = try #require(coordinator.archivedAgentTracker.trackedSession(forPane: missingPaneUUID))
            let missingEnriched = try await coordinator.enrichTrackedSessionWithTranscriptPreview(
                missingTracked,
                failOnUnconfirmedError: true,
                chatHistoryProviderOverride: agyCore
            )
            #expect(!missingEnriched.hasConversationEvidence)

            // 2. Unreadable parent logs directory (`EACCES`, NOT `ENOENT`):
            //    MUST NOT be misclassified as `.historyMissing` — aborts explicit close with a skippable archive error!
            let deniedPaneUUID = UUID()
            let deniedPane = makePaneState(
                paneId: "%106",
                windowId: "@106",
                sessionName: "work",
                roomID: roomID,
                paneUUID: deniedPaneUUID,
                pluginID: "antigravity",
                sessionID: deniedSessionID,
                state: .idle
            )
            coordinator.archivedAgentTracker.observeLivePane(
                deniedPane,
                descriptor: AgentResumeDescriptor(
                    pluginID: "antigravity",
                    sessionID: deniedSessionID,
                    projectPath: "/tmp/repo",
                    configurationRoot: tempDir.path,
                    usesDefaultConfiguration: false,
                    automaticResumeUnavailableReason: nil
                )
            )
            let deniedTracked = try #require(coordinator.archivedAgentTracker.trackedSession(forPane: deniedPaneUUID))
            do {
                _ = try await coordinator.enrichTrackedSessionWithTranscriptPreview(
                    deniedTracked,
                    failOnUnconfirmedError: true,
                    chatHistoryProviderOverride: agyCore
                )
                Issue.record("Expected EACCES on Antigravity logs directory to abort explicit close")
            } catch {
                #expect(ArchivedAgentsWire.isSkippableArchiveCloseError(message: error.localizedDescription))
                #expect(error.localizedDescription.contains("Could not inspect the native Antigravity transcript file"))
            }
        }
    }
}

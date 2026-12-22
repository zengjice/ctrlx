import ArgumentParser
import Darwin
import Foundation
import Testing
@testable import CtrlxCLI

@Suite(.serialized)
struct CLIFullCapabilityCommandTests {
    // MARK: - Phase 0: Agent Control Plane & Consistency

    @Test
    func agentControlCommandsParseCleanly() throws {
        #expect(try CtrlxCLI.parseAsRoot(["agent", "inspect", "--pane", "%3", "--json"]) is AgentInspectCommand)
        #expect(try CtrlxCLI.parseAsRoot(["agent", "sync-title", "work:0", "Feature X", "--conversation", "conv-1", "--runtime", "rt-1", "--json"]) is AgentSyncTitleCommand)
        #expect(try CtrlxCLI.parseAsRoot(["agent", "model", "list", "--pane", "%3", "--json"]) is AgentModelListCommand)

        let modelSet = try #require(
            CtrlxCLI.parseAsRoot([
                "agent", "model", "set", "gpt-5.4",
                "--effort", "high",
                "--expected-conversation", "conv-1",
                "--expected-model", "gpt-5.3",
                "--pane", "%3",
            ]) as? AgentModelSetCommand
        )
        #expect(modelSet.model == "gpt-5.4")
        #expect(modelSet.effort == "high")
        #expect(modelSet.expectedConversation == "conv-1")

        #expect(try CtrlxCLI.parseAsRoot(["agent", "model", "shortcuts", "--pane", "%3", "--json"]) is AgentModelShortcutsCommand)
        #expect(try CtrlxCLI.parseAsRoot(["agent", "yolo", "on", "--pane", "%3"]) is AgentYoloCommand)
        #expect(try CtrlxCLI.parseAsRoot(["agent", "trust-hooks", "--pane", "%3"]) is AgentTrustHooksCommand)
        #expect(try CtrlxCLI.parseAsRoot(["agent", "mark-handled", "--pane", "%3"]) is AgentMarkHandledCommand)
        #expect(try CtrlxCLI.parseAsRoot(["agent", "restart", "--pane", "%3", "--logout"]) is AgentRestartCommand)
        #expect(try CtrlxCLI.parseAsRoot(["agent", "recover", "resume", "--pane", "%3"]) is AgentRecoverCommand)
        #expect(try CtrlxCLI.parseAsRoot(["agent", "handoff", "retry", "--pane", "%3"]) is AgentHandoffRetryCommand)
        #expect(try CtrlxCLI.parseAsRoot(["agent", "form", "list", "--json"]) is AgentFormListCommand)
        #expect(try CtrlxCLI.parseAsRoot(["agent", "form", "respond", "--request-id", "req-1", "--decision", "allow", "--pane", "%3"]) is AgentFormRespondCommand)
    }

    @Test
    func renameWindowSyncAgentFlagValidation() throws {
        let valid = try #require(
            CtrlxCLI.parseAsRoot([
                "rename-window", "work:0", "Auth Refactor",
                "--sync-agent",
                "--expected-conversation", "conv-123",
                "--expected-runtime", "rt-1",
            ]) as? RenameWindowCommand
        )
        #expect(valid.syncAgent)
        #expect(valid.expectedConversation == "conv-123")
        #expect(valid.expectedRuntime == "rt-1")

        let invalid = try #require(
            CtrlxCLI.parseAsRoot([
                "rename-window", "work:0", "Title",
                "--expected-conversation", "conv-123",
            ]) as? RenameWindowCommand
        )
        #expect(throws: ValidationError.self) { try invalid.run() }
    }

    @Test
    func roomLabelCommandsRejectWindowOverride() throws {
        let titleCmd = try #require(CtrlxCLI.parseAsRoot(["set-title", "My Room", "--window", "work:0"]) as? SetTitleCommand)
        #expect(throws: ValidationError.self) { try titleCmd.run() }

        let colorCmd = try #require(CtrlxCLI.parseAsRoot(["set-color", "blue", "--window", "work:0"]) as? SetColorCommand)
        #expect(throws: ValidationError.self) { try colorCmd.run() }

        let emojiCmd = try #require(CtrlxCLI.parseAsRoot(["set-emoji", "🚀", "--window", "work:0"]) as? SetEmojiCommand)
        #expect(throws: ValidationError.self) { try emojiCmd.run() }

        let pinCmd = try #require(CtrlxCLI.parseAsRoot(["set-pinned", "on", "--window", "work:0"]) as? SetPinnedCommand)
        #expect(throws: ValidationError.self) { try pinCmd.run() }
    }

    @Test
    func orbieWorkflowParityCommandsAndNotifyFlag() throws {
        let runID = UUID()
        let invID = UUID()
        let reqID = UUID()

        let start = try #require(
            CtrlxCLI.parseAsRoot([
                "orbie", "workflows", "start", runID.uuidString,
                "--revision", "2",
                "--request-id", reqID.uuidString,
                "--expires-at", "2027-01-01T00:00:00Z",
                "--notify",
            ]) as? OrbieWorkflowsStartCommand
        )
        let startParams = try start.parameters()
        #expect(startParams["notify"] == .bool(true))

        let invs = try #require(
            CtrlxCLI.parseAsRoot(["orbie", "workflows", "invocations", runID.uuidString, "--limit", "10", "--offset", "2"]) as? OrbieWorkflowsInvocationsCommand
        )
        #expect(try invs.parameters() == ["runID": .string(runID.uuidString), "offset": .int(2), "limit": .int(10)])

        let text = try #require(
            CtrlxCLI.parseAsRoot(["orbie", "workflows", "text", runID.uuidString, invID.uuidString, "--part", "input", "--offset", "0"]) as? OrbieWorkflowsTextCommand
        )
        #expect(try text.parameters()["part"] == .string("input"))

        let bg = try #require(
            CtrlxCLI.parseAsRoot(["orbie", "workflows", "background-result", runID.uuidString, invID.uuidString]) as? OrbieWorkflowsBackgroundResultCommand
        )
        #expect(try bg.parameters()["runID"] == .string(runID.uuidString))
    }

    // MARK: - R10, R11, R18, R20, R27, R28, R32: Design-Doc Command Invocations & Payload Parity

    @Test
    func designDocInvocationsParseAndProduceExpectedPayloads() throws {
        let id = UUID().uuidString
        let inv = UUID().uuidString
        let att = UUID().uuidString
        let tab1 = UUID().uuidString
        let tab2 = UUID().uuidString
        let hex64 = String(repeating: "a1", count: 32)

        // R32: agent model shortcuts show|hide
        let hideShortcuts = try #require(
            CtrlxCLI.parseAsRoot(["agent", "model", "shortcuts", "hide", "--model", "gpt-5", "--effort", "low", "--pane", "%1"]) as? AgentModelShortcutsCommand
        )
        let hidden = hideShortcuts.resolvedHiddenSets(currentHiddenModels: ["old"], currentHiddenEfforts: [])
        #expect(hidden.models == ["gpt-5", "old"])
        #expect(hidden.efforts == ["low"])

        let showShortcuts = try #require(
            CtrlxCLI.parseAsRoot(["agent", "model", "shortcuts", "show", "--model", "gpt-5", "--pane", "%1"]) as? AgentModelShortcutsCommand
        )
        let shown = showShortcuts.resolvedHiddenSets(currentHiddenModels: ["gpt-5", "old"], currentHiddenEfforts: ["low"])
        #expect(shown.models == ["old"])
        #expect(shown.efforts == ["low"])

        // R32: agent form respond --allow / --deny / --choice
        let allowForm = try #require(
            CtrlxCLI.parseAsRoot(["agent", "form", "respond", "--request-id", "req-1", "--allow", "--pane", "%1"]) as? AgentFormRespondCommand
        )
        #expect(try allowForm.parameters()["decision"] == .string("allow"))

        let denyForm = try #require(
            CtrlxCLI.parseAsRoot(["agent", "form", "respond", "--request-id", "req-1", "--deny", "--text", "not now", "--pane", "%1"]) as? AgentFormRespondCommand
        )
        #expect(try denyForm.parameters()["decision"] == .string("deny"))

        let choiceForm = try #require(
            CtrlxCLI.parseAsRoot(["agent", "form", "respond", "--request-id", "req-1", "--choice", "opt-a", "--pane", "%1"]) as? AgentFormRespondCommand
        )
        #expect(try choiceForm.parameters()["choices"] == .array([.string("opt-a")]))

        // R32: paste --text <str>
        let pasteOpt = try #require(CtrlxCLI.parseAsRoot(["paste", "--text", "line1\nline2", "--pane", "%1"]) as? PasteCommand)
        #expect(try pasteOpt.resolvedContent() == "line1\nline2")
        let pastePos = try #require(CtrlxCLI.parseAsRoot(["paste", "hello world", "--pane", "%1"]) as? PasteCommand)
        #expect(try pastePos.resolvedContent() == "hello world")

        // R32: workbench set-split | clear
        let wbSet = try #require(CtrlxCLI.parseAsRoot(["workbench", "set-split", "--room", "work", "--left", "w1", "--right", "w2"]) as? WorkbenchCommand)
        #expect(try wbSet.parameters()["left_window_id"] == .string("w1"))
        let wbClear = try #require(CtrlxCLI.parseAsRoot(["workbench", "clear", "--room", "work"]) as? WorkbenchCommand)
        #expect(try wbClear.parameters()["clear"] == .bool(true))

        // R32: tab-layout ungroup | move | move-to-end | group | move-group
        let ungroup = try #require(CtrlxCLI.parseAsRoot(["tab-layout", "ungroup", "--room", id, "--tab", "window:\(tab1)"]) as? TabLayoutCommand)
        let ungroupReq = try ungroup.buildRequestPayload()
        #expect(ungroupReq.objectValue?["sessionID"] == .string(id))
        #expect(ungroupReq.objectValue?["edit"]?.objectValue?["ungroup"] != nil)

        let group = try #require(CtrlxCLI.parseAsRoot(["tab-layout", "group", "--room", id, "--tab", "window:\(tab1)", "--with", "file:\(tab2)"]) as? TabLayoutCommand)
        #expect(try group.buildRequestPayload().objectValue?["edit"]?.objectValue?["group"] != nil)

        let moveEnd = try #require(CtrlxCLI.parseAsRoot(["tab-layout", "move-to-end", "--room", id, "--tab", "window:\(tab1)", "--after", "window:\(tab2)"]) as? TabLayoutCommand)
        #expect(try moveEnd.buildRequestPayload().objectValue?["edit"]?.objectValue?["moveToEnd"] != nil)

        // R32: events --topic agent,workflow & stream --raw
        let evCmd = try #require(CtrlxCLI.parseAsRoot(["events", "--topic", "agent,workflow"]) as? EventsCommand)
        #expect(try evCmd.resolvedTopics() == ["agent", "workflow"])
        let streamRaw = try #require(CtrlxCLI.parseAsRoot(["stream", "--raw", "--pane", "%1"]) as? StreamCommand)
        #expect(streamRaw.raw == true)

        // R27 & R28: workflow list/runs/start/approvals/approve/reject
        let wfList = try #require(CtrlxCLI.parseAsRoot(["workflow", "list", "--query", "demo", "--tag", "prod", "--limit", "5"]) as? WorkflowListCommand)
        let wfListParams = try wfList.parameters()
        #expect(wfListParams["query"] == .string("demo") && wfListParams["tag"] == .string("prod") && wfListParams["limit"] == .int(5))

        let wfRuns = try #require(CtrlxCLI.parseAsRoot(["workflow", "runs", id, "--limit", "3"]) as? WorkflowRunsCommand)
        #expect(try wfRuns.parameters()["definition_id"] == .string(id) && wfRuns.parameters()["limit"] == .int(3))

        let wfStart = try #require(
            CtrlxCLI.parseAsRoot([
                "workflow", "start", id,
                "--revision", "1",
                "--expires-at", "2027-01-01T00:00:00Z",
                "--task", "Review changes",
                "--attachment", att,
                "--notify",
            ]) as? WorkflowStartCommand
        )
        let wfStartParams = try wfStart.parameters()
        #expect(wfStartParams["notify"] == .bool(true))
        #expect(wfStartParams["initial_input"]?.objectValue?["attachmentIDs"] == .array([.string(att)]))

        let wfApprovals = try #require(CtrlxCLI.parseAsRoot(["workflow", "approvals", id]) as? WorkflowApprovalsCommand)
        #expect(try wfApprovals.parameters()["run_id"] == .string(id))

        let wfApprove = try #require(
            CtrlxCLI.parseAsRoot(["workflow", "approve", id, "--approval-id", inv, "--note", "Reviewed manifest"]) as? WorkflowApproveCommand
        )
        let wfApproveParams = try wfApprove.parameters()
        #expect(wfApproveParams["run_id"] == .string(id) && wfApproveParams["invocation_id"] == .string(inv) && wfApproveParams["approve"] == .bool(true) && wfApproveParams["note"] == .string("Reviewed manifest"))
        #expect(wfApproveParams["revision"] == nil)

        // Orbiter send with --text
        let orbSend = try #require(
            CtrlxCLI.parseAsRoot(["orbiter", "send", "bot/\(id)", "--text", "Run check", "--message-id", inv]) as? OrbiterSendCommand
        )
        #expect(try orbSend.parameters()["text"] == .string("Run check"))

        // R10: notes patch --file encodes patch_file (local) or patch (remote)
        let tmpPatch = FileManager.default.temporaryDirectory.appendingPathComponent("patch-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpPatch) }
        try Data(#"{"blocks":[{"text":{"_0":"updated"}}]}"#.utf8).write(to: tmpPatch)
        let localPatch = try #require(
            CtrlxCLI.parseAsRoot(["notes", "patch", id, "--revision", inv, "--file", tmpPatch.path, "--room", "work"]) as? NotesPatchCommand
        )
        #expect(try localPatch.parameters()["patch_file"] == .string(tmpPatch.standardizedFileURL.path))
        let remotePatch = try #require(
            CtrlxCLI.parseAsRoot(["notes", "patch", id, "--revision", inv, "--file", tmpPatch.path, "--room", "work", "--host", "pair-1"]) as? NotesPatchCommand
        )
        #expect(try remotePatch.parameters()["patch"] != nil && remotePatch.parameters()["patch_file"] == nil)

        // R11: notes thumbnail supports --index and 64-hex --image-id (not UUID)
        #expect(try CtrlxCLI.parseAsRoot(["notes", "thumbnail", id, "--index", "1", "--room", "work"]) is NotesThumbnailCommand)
        #expect(try CtrlxCLI.parseAsRoot(["notes", "thumbnail", id, "--image-id", hex64, "--room", "work"]) is NotesThumbnailCommand)
        #expect(throws: ValidationError.self) { _ = try notesContentID(UUID().uuidString) }
        #expect(try notesContentID(hex64) == hex64)
        #expect(throws: (any Error).self) {
            _ = try CtrlxCLI.parseAsRoot(["notes", "thumbnail", id, "--image-id", hex64, "--index", "0", "--room", "work"])
        }

        // R18 & R20: files list rejects --room + --pane; pane-processes rejects --window + --pane
        #expect(throws: (any Error).self) {
            _ = try CtrlxCLI.parseAsRoot(["files", "list", "--room", "work", "--pane", "%1"])
        }
        #expect(throws: (any Error).self) {
            _ = try CtrlxCLI.parseAsRoot(["pane-processes", "--window", "@1", "--pane", "%1"])
        }

        // R24: browser --socket --json and ios --json parse cleanly
        let brId = try #require(CtrlxCLI.parseAsRoot(["browser", "identity", "--socket", "/tmp/b.sock", "--json"]) as? BrowserIdentityCommand)
        #expect(brId.browserOptions.socket == "/tmp/b.sock" && brId.browserOptions.json == true)
        let iosId = try #require(CtrlxCLI.parseAsRoot(["ios", "identity", "--json"]) as? SimulatorActionCommand)
        #expect(iosId.operation == "identity" && iosId.json == true)
    }

    // MARK: - R23 & R24: Leading Global Options, Local-Only Rejection & Readable Validation Errors

    @Test
    func leadingGlobalOptionsNormalizeBeforeSubcommand() throws {
        let normalized = CtrlxCLI.normalizeLeadingGlobalOptions(["--host", "PAIR_ID", "dashboard", "--json"])
        #expect(normalized == ["dashboard", "--json", "--host", "PAIR_ID"])
        let parsed = try #require(CtrlxCLI.parseNormalized(["--host", "PAIR_ID", "dashboard", "--json"]) as? DashboardCommand)
        #expect(parsed.options.remoteHostID == "PAIR_ID")
        #expect(parsed.options.json == true)

        // Passthrough args after -- must never be touched
        let passthrough = CtrlxCLI.normalizeLeadingGlobalOptions(["--socket", "/tmp/a.sock", "browser", "command", "--tab", "t1", "--", "get", "title"])
        #expect(passthrough == ["browser", "command", "--tab", "t1", "--socket", "/tmp/a.sock", "--", "get", "title"])
    }

    @Test
    func localOnlyCommandsRejectRemoteHostWithoutSocketCall() throws {
        let localOnlyInvocations: [[String]] = [
            ["ping", "--host", "pair-HK"],
            ["wait-ready", "--host", "pair-HK"],
            ["identify", "--host", "pair-HK"],
            ["plugin", "list", "--host", "pair-HK"],
            ["plugin", "logs", "codex", "--host", "pair-HK"],
            ["hosts", "list", "--host", "pair-HK"],
            ["hosts", "workspace", "local", "--host", "pair-HK"],
            ["doctor", "--host", "pair-HK"],
            ["cache", "info", "--host", "pair-HK"],
            ["relay", "speed-test", "--host", "pair-HK"],
            ["agent-plugin", "status", "codex", "--host", "pair-HK"],
            ["context", "read", "--handoff", UUID().uuidString, "--host", "pair-HK"],
            ["apply", "layout.yml", "--host", "pair-HK"],
            ["edit", "/tmp/a.txt", "--host", "pair-HK"],
            ["pairing", "status", "--host", "pair-HK"],
            ["license", "status", "--host", "pair-HK"],
            ["feishu", "status", "--host", "pair-HK"],
            ["events", "--host", "pair-HK"],
            ["wait", "agent", "--until", "idle", "--pane", "%1", "--host", "pair-HK"],
            ["stream", "--pane", "%1", "--host", "pair-HK"],
            ["hosts", "reconnect", "pair-HK", "--host", "pair-HK"],
            ["orbie", "engines", "--host", "pair-HK"],
            ["workflow", "status", "--invocation", UUID().uuidString, "--host", "pair-HK"],
        ]

        for argv in localOnlyInvocations {
            let parsed = try CtrlxCLI.parseAsRoot(argv)
            if let local = parsed as? any LocalRPCCommand {
                #expect(throws: ValidationError.self, "Expected --host rejection for \(argv)") {
                    _ = try local.parameters()
                }
            } else if let orbie = parsed as? any OrbieRPCCommand {
                #expect(throws: ValidationError.self, "Expected --host rejection for \(argv)") {
                    try orbie.run()
                }
            } else {
                #expect(throws: ValidationError.self, "Expected --host rejection for \(argv)") {
                    var mutable = parsed
                    try mutable.run()
                }
            }
        }
    }

    @Test
    func readableCLIErrorMessageUnwrapsValidationError() {
        let msg = CtrlxCLI.readableCLIErrorMessage(for: ValidationError("Layout file not found: /nope.yml"))
        #expect(msg == "Layout file not found: /nope.yml")
        #expect(!msg.contains("ArgumentParser.ValidationError"))
    }

    @Test
    func remoteHostPreservesRemotePathsAndSuppressesLocalTmuxPane() throws {
        let localOpts = try GlobalOptions.parse([])
        #expect(localOpts.remoteHostID == nil)
        #expect(hostPathParameter("~/repo", options: localOpts).hasPrefix("/"))

        let remoteOpts = try GlobalOptions.parse(["--host", "pair-HK"])
        #expect(remoteOpts.remoteHostID == "pair-HK")
        #expect(remoteOpts.callingPaneId == nil)
        #expect(hostPathParameter("~/remote-repo", options: remoteOpts) == "~/remote-repo")
        #expect(hostPathParameter("relative/dir", options: remoteOpts) == "relative/dir")
    }

    // MARK: - R26: Manifest-Driven Sidecar Process Discovery

    @Test
    func browserProcessCatalogHonorsManifestProcessNamesAndDisabledState() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-cat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let customDir = root.appendingPathComponent("plugins/custom-agent", isDirectory: true)
        try FileManager.default.createDirectory(at: customDir, withIntermediateDirectories: true)
        try Data("""
        {"id":"custom-agent","display_name":"Custom Agent","process_names":["my-agent","my-agent-alias"]}
        """.utf8).write(to: customDir.appendingPathComponent("plugin.json"))
        try Data("""
        {"schemaVersion":1,"plugins":[{"id":"custom-agent","enabled":true},{"id":"pi","enabled":false}]}
        """.utf8).write(to: root.appendingPathComponent("registry.json"))

        let catalog = AgentBrowserProcessCatalog.load(ctrlxRoot: root)
        #expect(catalog.enabled["my-agent"] == "Custom Agent")
        #expect(catalog.enabled["my-agent-alias"] == "Custom Agent")
        #expect(catalog.disabled.contains("pi"))

        let customProc = AgentBrowserProcess(pid: 50, parentPID: 1, uid: 501, executable: "/usr/local/bin/my-agent-alias", startSeconds: 10, startMicros: 0)
        let disabledPi = AgentBrowserProcess(pid: 60, parentPID: 1, uid: 501, executable: "/usr/local/bin/pi", startSeconds: 10, startMicros: 0)
        let shellChild = AgentBrowserProcess(pid: 51, parentPID: 50, uid: 501, executable: "/bin/zsh", startSeconds: 11, startMicros: 0)
        let piChild = AgentBrowserProcess(pid: 61, parentPID: 60, uid: 501, executable: "/bin/zsh", startSeconds: 11, startMicros: 0)

        let byPID = [50: customProc, 51: shellChild, 60: disabledPi, 61: piChild]
        let client = AgentBrowserProcessClient(
            inspect: { pid in
                guard let p = byPID[Int(pid)] else { throw AgentBrowserTransport.Failure("missing") }
                return p
            },
            nativeTUIParent: { _ in nil },
            processCatalog: { catalog }
        )

        #expect(try client.callingAgent(from: 51, uid: 501) == customProc)
        #expect(throws: AgentBrowserTransport.Failure.self) {
            _ = try client.callingAgent(from: 61, uid: 501)
        }
    }

    // MARK: - R09, R16, R22: Streaming Quiet Handshake, Wait States/Exit-124 & Legacy Log Follow

    @Test
    func waitAgentExitsImmediatelyOnQuietHandshakeMatch() throws {
        let sockPath = "/tmp/cx-wq-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }
        let listenFD = try bindUnixSocket(at: sockPath)
        defer { close(listenFD) }

        let serverReady = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            serverReady.signal()
            let clientFD = accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { close(clientFD) }
            var buf = [UInt8](repeating: 0, count: 4_096)
            _ = Darwin.read(clientFD, &buf, buf.count)
            let hs = JSONRPCResponse(
                id: "w-1",
                result: [
                    "subscription_id": .string(UUID().uuidString),
                    "subscribed": .bool(true),
                    "snapshot": .object([
                        "agents": .object([
                            "%7": .object(["agent_state": .string("idle")]),
                        ]),
                    ]),
                ],
                stream: true
            )
            if var data = try? JSONEncoder().encode(hs) {
                data.append(10)
                data.withUnsafeBytes { _ = Darwin.write(clientFD, $0.baseAddress, $0.count) }
            }
            // Deliberately stay quiet for 3 seconds — CLI MUST return immediately on handshake match!
            Thread.sleep(forTimeInterval: 3.0)
        }
        serverReady.wait()

        let started = ContinuousClock.now
        let cmd = try #require(
            CtrlxCLI.parseAsRoot(["wait", "agent", "--pane", "%7", "--until", "idle", "--timeout", "1", "--socket", sockPath, "--json"]) as? WaitAgentCommand
        )
        try cmd.run()
        let elapsed = ContinuousClock.now - started
        #expect(elapsed < .milliseconds(700))
    }

    @Test
    func waitAgentAndWorkflowSupportAllStatesAndExit124OnTimeout() throws {
        // 1. WaitAgent --until working & ended via events
        let sock1 = "/tmp/cx-wa-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sock1) }
        let fd1 = try bindUnixSocket(at: sock1)
        defer { close(fd1) }
        let ready1 = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            ready1.signal()
            let client = accept(fd1, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var buf = [UInt8](repeating: 0, count: 4_096)
            _ = Darwin.read(client, &buf, buf.count)
            let encoder = JSONEncoder()
            func send(_ data: Data) {
                var frame = data
                frame.append(10)
                frame.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
            }
            if let hs = try? encoder.encode(JSONRPCResponse(id: "w1", result: ["subscription_id": .string("s1"), "subscribed": .bool(true), "snapshot": .object(["agents": .object(["%9": .object(["agent_state": .string("idle")])])])], stream: true)) {
                send(hs)
            }
            if let ev = try? encoder.encode(JSONRPCStreamEvent(id: "w1", event: "agent.removed", seq: 1, data: ["pane_id": .string("%9")])) {
                send(ev)
            }
        }
        ready1.wait()
        let waitEnded = try #require(CtrlxCLI.parseAsRoot(["wait", "agent", "--pane", "%9", "--until", "ended", "--timeout", "2", "--socket", sock1]) as? WaitAgentCommand)
        try waitEnded.run()

        // 2. WaitWorkflow --until failed matches has_failed_invocation & approval_required matches pending_approval_id
        let runUUID = UUID().uuidString
        let sock2 = "/tmp/cx-wf-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sock2) }
        let fd2 = try bindUnixSocket(at: sock2)
        defer { close(fd2) }
        let ready2 = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            ready2.signal()
            let client = accept(fd2, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var buf = [UInt8](repeating: 0, count: 4_096)
            _ = Darwin.read(client, &buf, buf.count)
            let encoder = JSONEncoder()
            func send(_ data: Data) {
                var frame = data
                frame.append(10)
                frame.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
            }
            if let hs = try? encoder.encode(JSONRPCResponse(id: "wf1", result: ["subscription_id": .string("s2"), "subscribed": .bool(true), "snapshot": .object(["workflows": .object([runUUID: .object(["status": .string("running"), "has_failed_invocation": .bool(false)])])])], stream: true)) {
                send(hs)
            }
            if let ev = try? encoder.encode(JSONRPCStreamEvent(id: "wf1", event: "workflow.run.updated", seq: 1, data: ["run_id": .string(runUUID), "status": .string("paused"), "has_failed_invocation": .bool(true)])) {
                send(ev)
            }
        }
        ready2.wait()
        let waitFailed = try #require(CtrlxCLI.parseAsRoot(["wait", "workflow", runUUID, "--until", "failed", "--timeout", "2", "--socket", sock2]) as? WaitWorkflowCommand)
        try waitFailed.run()

        // 3. Timeout exits with ExitCode(124)
        let sock3 = "/tmp/cx-wt-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sock3) }
        let fd3 = try bindUnixSocket(at: sock3)
        defer { close(fd3) }
        let ready3 = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            ready3.signal()
            let client = accept(fd3, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var buf = [UInt8](repeating: 0, count: 4_096)
            _ = Darwin.read(client, &buf, buf.count)
            if var data = try? JSONEncoder().encode(JSONRPCResponse(id: "wt1", result: ["subscribed": .bool(true), "snapshot": .object(["agents": .object(["%9": .object(["agent_state": .string("working")])])])], stream: true)) {
                data.append(10)
                data.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
            }
            Thread.sleep(forTimeInterval: 1.0)
        }
        ready3.wait()
        let waitTimeout = try #require(CtrlxCLI.parseAsRoot(["wait", "agent", "--pane", "%9", "--until", "idle", "--timeout", "0.2", "--socket", sock3, "--json"]) as? WaitAgentCommand)
        do {
            try waitTimeout.run()
            Issue.record("Expected timeout ExitCode(124)")
        } catch let code as ExitCode {
            #expect(code.rawValue == 124)
        }
    }

    @Test
    func pluginLogsFollowFallbackPollsInJSONModeAcrossRotation() throws {
        let sockPath = "/tmp/cx-pl-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }
        let listenFD = try bindUnixSocket(at: sockPath)
        defer { close(listenFD) }

        final class RequestCounter: @unchecked Sendable {
            private let lock = NSLock()
            var methods: [String] = []
            func append(_ m: String) -> Int {
                lock.lock()
                defer { lock.unlock() }
                methods.append(m)
                return methods.count
            }
        }
        let counter = RequestCounter()
        let ready = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            ready.signal()
            let encoder = JSONEncoder()
            for step in 0..<4 {
                let client = accept(listenFD, nil, nil)
                guard client >= 0 else { break }
                var buf = [UInt8](repeating: 0, count: 4_096)
                let n = Darwin.read(client, &buf, buf.count)
                if n > 0, let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: Data(buf.prefix(n))) {
                    _ = counter.append(req.method)
                    let resp: JSONRPCResponse = switch step {
                    case 0:
                        .init(id: req.id, error: .init(code: "method_not_found", message: "Unknown method"))
                    case 1:
                        .init(id: req.id, result: ["lines": .array([.string("boot")])])
                    case 2:
                        .init(id: req.id, result: ["lines": .array([.string("boot"), .string("second")])])
                    default:
                        .init(id: req.id, result: ["lines": .array([.string("rotated-1")])])
                    }
                    if var data = try? encoder.encode(resp) {
                        data.append(10)
                        data.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
                    }
                }
                close(client)
            }
            // Close listening socket after 4th exchange so client exits cleanly.
            close(listenFD)
        }
        ready.wait()

        let cmd = try #require(
            CtrlxCLI.parseAsRoot(["plugin", "logs", "example", "-f", "--json", "--socket", sockPath]) as? PluginLogsCommand
        )
        try cmd.run()
        #expect(counter.methods == ["plugin.logs.stream", "plugin.logs", "plugin.logs", "plugin.logs"])
    }

    // MARK: - R33: Human-Readable Query Formatting

    @Test
    func humanFormattersProduceReadableTextInsteadOfCompactJSON() {
        let inspectOut = formatHumanResult([
            "pane_id": .string("%3"),
            "room": .string("work"),
            "window_id": .string("@1"),
            "window_name": .string("main"),
            "plugin_id": .string("codex"),
            "agent_state": .string("idle"),
            "yolo_mode": .bool(false),
        ], method: "agent.inspect")
        #expect(inspectOut?.contains("pane: %3") == true)
        #expect(inspectOut?.hasPrefix("{") == false)

        let notesOut = formatHumanResult([
            "notes": .array([
                .object(["id": .string("n1"), "status": .string("active"), "image_count": .int(2), "text": .string("Check logs")]),
            ]),
        ], method: "notes.list")
        #expect(notesOut == "n1\tactive\t-\t2img\tCheck logs")

        let wfOut = formatHumanResult([
            "definitions": .object([
                "items": .array([
                    .object(["id": .string("w1"), "revision": .int(2), "nodeCount": .int(3), "name": .string("Review"), "tags": .array([.string("ci")])]),
                ]),
            ]),
        ], method: "workflow.list")
        #expect(wfOut == "w1\trev:2\t3nodes\tReview\tci")

        let modelsOut = formatHumanResult([
            "selection": .object(["model": .string("gpt-5.4"), "effort": .string("high")]),
            "models": .array([.object(["id": .string("gpt-5.4"), "name": .string("GPT-5.4"), "efforts": .array([.string("low"), .string("high")])])]),
        ], method: "agent.model.list")
        #expect(modelsOut?.contains("current: gpt-5.4 effort=high") == true)
        #expect(modelsOut?.contains("gpt-5.4\tGPT-5.4\tlow,high") == true)

        // R40: hosts list uses real HostDiagnosticsCLI keys (`kind`, `host_connected`, `relay_connected`)
        let hostsOut = formatHumanResult([
            "hosts": .array([
                .object(["id": .string("local"), "name": .string("Studio Mac"), "kind": .string("local")]),
                .object(["id": .string("pair-1"), "name": .string("Mini"), "kind": .string("paired"), "host_connected": .bool(true), "relay_connected": .bool(true), "connection": .string("Connected")]),
                .object(["id": .string("pair-2"), "name": .string("Air"), "kind": .string("paired"), "host_connected": .bool(false), "relay_connected": .bool(true), "connection": .string("Host Offline")]),
                .object(["id": .string("pair-3"), "name": .string("Pro"), "kind": .string("paired"), "host_connected": .bool(false), "relay_connected": .bool(false), "connection": .string("Disconnected")]),
            ]),
        ], method: "host.list")
        #expect(hostsOut?.contains("local\tlocal\tStudio Mac") == true)
        #expect(hostsOut?.contains("pair-1\tconnected\tMini\tConnected") == true)
        #expect(hostsOut?.contains("pair-2\trelay_only\tAir\tHost Offline") == true)
        #expect(hostsOut?.contains("pair-3\toffline\tPro\tDisconnected") == true)

        // R33: cache.info, relay.speedTest, system.diagnostics, workflow.run, orbiter.show
        let cacheOut = formatHumanResult([
            "files": .object(["path": .string("/tmp/cache"), "disk_bytes": .int(1_024), "reclaimable_bytes": .int(512), "maximum_bytes": .int(4_096)]),
            "network": .object(["disk_bytes": .int(100), "memory_bytes": .int(50)]),
        ], method: "cache.info")
        #expect(cacheOut?.contains("files: 1024 B") == true && cacheOut?.hasPrefix("{") == false)

        let speedOut = formatHumanResult([
            "connection_ms": .double(12.3),
            "latency_ms": .double(25.4),
            "jitter_ms": .double(1.2),
            "upload_mbps": .double(88.5),
            "download_mbps": .double(120.0),
        ], method: "relay.speedTest")
        #expect(speedOut?.contains("latency: 25.4 ms") == true && speedOut?.contains("download: 120.00 Mbps") == true)

        let doctorOut = formatHumanResult([
            "cli": .object(["version": .string("1.24"), "socket": .string("/tmp/ctrlx.sock")]),
            "host": .object(["app_version": .string("1.24"), "api_version": .int(2)]),
        ], method: "system.diagnostics")
        #expect(doctorOut?.contains("cli: 1.24") == true && doctorOut?.contains("host: 1.24") == true)

        let runOut = formatHumanResult([
            "run": .object([
                "summary": .object([
                    "id": .string("run-1"), "name": .string("Deploy"), "status": .string("running"),
                    "revision": .int(3), "round": .int(1), "roundLimit": .int(2),
                ]),
                "nodes": .array([.object(["name": .string("Build")])]),
            ]),
        ], method: "workflow.run")
        #expect(runOut?.contains("status: running") == true && runOut?.contains("round: 1/2") == true)

        // R56: Real OrbiterBot JSON omits computed `conversationID` and only encodes `id: UUID`;
        // orbiter.show must still format `id: bot/<UUID>` so it is directly reusable in follow-up queries.
        let botUUID = UUID().uuidString
        let orbiterOut = formatHumanResult([
            "bot": .object(["id": .string(botUUID), "name": .string("Watcher"), "state": .string("active"), "revision": .int(2)]),
        ], method: "orbiter.show")
        #expect(orbiterOut?.contains("id: bot/\(botUUID)") == true)
        #expect(orbiterOut?.contains("bot_id: \(botUUID)") == true)
        #expect(orbiterOut?.contains("state: active") == true)

        // R33: workflow.show and workflow.invocations produce readable text instead of raw JSON
        let wfShowOut = formatHumanResult([
            "definition": .object([
                "id": .string("wf-1"), "name": .string("Nightly"), "revision": .int(4),
                "roundLimit": .int(3), "nodes": .array([.object([:]), .object([:])]), "edges": .array([.object([:])]),
            ]),
        ], method: "workflow.show")
        #expect(wfShowOut?.contains("name: Nightly") == true && wfShowOut?.contains("nodes: 2") == true)

        let wfInvOut = formatHumanResult([
            "invocations": .object([
                "items": .array([
                    .object(["id": .string("inv-1"), "nodeID": .string("n1"), "round": .int(1), "status": .string("succeeded")]),
                ]),
                "nextOffset": .int(10),
            ]),
        ], method: "workflow.invocations")
        #expect(wfInvOut?.contains("inv-1\tn1\tr1\tsucceeded") == true && wfInvOut?.contains("next_offset: 10") == true)
    }

    // MARK: - Round 2 Regressions: R36, R12, R16, R32, R39, R43, R44

    @Test
    func roomPropertyCommandsHonorExplicitPaneOverTmuxEnvLocallyAndRemotely() throws {
        // R36: explicit --pane %7 must beat $TMUX_PANE=%2 for set-title/color/emoji/pinned
        let prevPane = ProcessInfo.processInfo.environment["TMUX_PANE"]
        setenv("TMUX_PANE", "%2", 1)
        defer {
            if let prevPane {
                setenv("TMUX_PANE", prevPane, 1)
            } else {
                unsetenv("TMUX_PANE")
            }
        }

        let sock = "/tmp/cx-r36-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sock) }
        let fd = try bindUnixSocket(at: sock)
        defer { close(fd) }

        final class Captured: @unchecked Sendable {
            private let lock = NSLock()
            var requests: [JSONRPCRequest] = []
            func append(_ req: JSONRPCRequest) {
                lock.lock()
                requests.append(req)
                lock.unlock()
            }
        }
        let captured = Captured()
        let ready = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            ready.signal()
            for _ in 0..<5 {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { break }
                var buf = [UInt8](repeating: 0, count: 4_096)
                let n = Darwin.read(client, &buf, buf.count)
                if n > 0, let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: Data(buf.prefix(n))) {
                    captured.append(req)
                    if var resp = try? JSONEncoder().encode(JSONRPCResponse(id: req.id, result: ["ok": .bool(true)])) {
                        resp.append(10)
                        resp.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
                    }
                }
                close(client)
            }
        }
        ready.wait()

        let cmds: [[String]] = [
            ["set-title", "Target", "--pane", "%7", "--socket", sock],
            ["set-color", "blue", "--pane", "%7", "--socket", sock],
            ["set-emoji", "🔥", "--pane", "%7", "--socket", sock],
            ["set-pinned", "on", "--pane", "%7", "--socket", sock],
            ["set-title", "RemoteTarget", "--pane", "%7", "--host", "pair-R", "--socket", sock],
        ]
        for argv in cmds {
            var parsed = try CtrlxCLI.parseAsRoot(argv)
            try parsed.run()
        }
        #expect(captured.requests.count == 5)
        for req in captured.requests {
            #expect(req.params["pane_id"]?.stringValue == "%7")
        }
        #expect(captured.requests.last?.params["host"]?.stringValue == "pair-R")
    }

    @Test
    func streamAndPluginLogsExitNonZeroOnStreamLaggedAndZeroOnCompleted() throws {
        // R12: 3 stream types x 2 outputs cover completed (0), stream_lagged (1), host_shutting_down (1),
        // unexpected EOF right after handshake (1), and explicit --timeout (0).
        enum ServerEnd {
            case end(reason: String)
            case unexpectedEOF
            case holdOpen
        }

        func runStreamScenario(argv: [String], mode: ServerEnd) throws -> Bool {
            let sock = "/tmp/cx-r12-\(UUID().uuidString.prefix(8)).sock"
            defer { try? FileManager.default.removeItem(atPath: sock) }
            let fd = try bindUnixSocket(at: sock)
            defer { close(fd) }
            let ready = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                ready.signal()
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                defer { close(client) }
                var buf = [UInt8](repeating: 0, count: 4_096)
                _ = Darwin.read(client, &buf, buf.count)
                let encoder = JSONEncoder()
                func send(_ data: Data) {
                    var frame = data
                    frame.append(10)
                    frame.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
                }
                if let hs = try? encoder.encode(JSONRPCResponse(id: "s1", result: ["subscription_id": .string("sub"), "subscribed": .bool(true), "snapshot_base64": .string(Data("ABC".utf8).base64EncodedString()), "lines": .array([.string("boot")])], stream: true)) {
                    send(hs)
                }
                switch mode {
                case let .end(reason):
                    if let end = try? encoder.encode(JSONRPCStreamEvent(id: "s1", event: "stream.end", reason: reason)) {
                        send(end)
                    }
                case .unexpectedEOF:
                    break // close socket immediately after handshake without stream.end
                case .holdOpen:
                    Thread.sleep(forTimeInterval: 0.4)
                }
            }
            ready.wait()
            var cmd = try CtrlxCLI.parseAsRoot(argv + ["--socket", sock])
            do {
                try cmd.run()
                return true
            } catch is ExitCode {
                return false
            }
        }

        let matrix: [[String]] = [
            ["stream", "--pane", "%1", "--raw"],
            ["stream", "--pane", "%1", "--json"],
            ["plugin", "logs", "codex", "-f"],
            ["plugin", "logs", "codex", "-f", "--json"],
            ["events", "--topic", "agent"],
            ["events", "--topic", "agent", "--json"],
        ]
        for argv in matrix {
            #expect(try runStreamScenario(argv: argv, mode: .end(reason: "completed")) == true, "completed should succeed for \(argv)")
            #expect(try runStreamScenario(argv: argv, mode: .end(reason: "stream_lagged")) == false, "stream_lagged should fail for \(argv)")
            #expect(try runStreamScenario(argv: argv, mode: .end(reason: "host_shutting_down")) == false, "host_shutting_down should fail for \(argv)")
            #expect(try runStreamScenario(argv: argv, mode: .unexpectedEOF) == false, "unexpected EOF should fail for \(argv)")
        }
        #expect(try runStreamScenario(argv: ["stream", "--pane", "%1", "--raw", "--timeout", "0.1"], mode: .holdOpen) == true)
        #expect(try runStreamScenario(argv: ["events", "--topic", "agent", "--timeout", "0.1"], mode: .holdOpen) == true)
    }

    @Test
    func waitAgentEndedMatchesNullStateAndWaitWorkflowFailedIgnoresNonFailureIssues() throws {
        // R16: Agent exits leaving surviving shell (agent_state == null) -> wait agent --until ended succeeds
        let sock1 = "/tmp/cx-r16-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sock1) }
        let fd1 = try bindUnixSocket(at: sock1)
        defer { close(fd1) }
        let ready1 = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            ready1.signal()
            let client = accept(fd1, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var buf = [UInt8](repeating: 0, count: 4_096)
            _ = Darwin.read(client, &buf, buf.count)
            let encoder = JSONEncoder()
            func send(_ data: Data) {
                var frame = data
                frame.append(10)
                frame.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
            }
            if let hs = try? encoder.encode(JSONRPCResponse(id: "a1", result: ["subscribed": .bool(true), "snapshot": .object(["agents": .object(["%5": .object(["agent_state": .string("working")])])])], stream: true)) {
                send(hs)
            }
            if let ev = try? encoder.encode(JSONRPCStreamEvent(id: "a1", event: "agent.state", seq: 1, data: ["pane_id": .string("%5"), "agent_state": .null])) {
                send(ev)
            }
        }
        ready1.wait()
        let waitEnded = try #require(CtrlxCLI.parseAsRoot(["wait", "agent", "--pane", "%5", "--until", "ended", "--timeout", "2", "--socket", sock1]) as? WaitAgentCommand)
        try waitEnded.run()

        // R39: running+Waiting for Agent and paused+Round limit reached do NOT trigger --until failed; times out with 124
        let runUUID = UUID().uuidString
        let sock2 = "/tmp/cx-r39-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sock2) }
        let fd2 = try bindUnixSocket(at: sock2)
        defer { close(fd2) }
        let ready2 = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            ready2.signal()
            let client = accept(fd2, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var buf = [UInt8](repeating: 0, count: 4_096)
            _ = Darwin.read(client, &buf, buf.count)
            let encoder = JSONEncoder()
            func send(_ data: Data) {
                var frame = data
                frame.append(10)
                frame.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
            }
            if let hs = try? encoder.encode(JSONRPCResponse(id: "w1", result: ["subscribed": .bool(true), "snapshot": .object(["workflows": .object([runUUID: .object(["status": .string("running"), "issue": .string("Waiting for Agent: Builder"), "has_failed_invocation": .bool(false)])])])], stream: true)) {
                send(hs)
            }
            if let ev = try? encoder.encode(JSONRPCStreamEvent(id: "w1", event: "workflow.run.updated", seq: 1, data: ["run_id": .string(runUUID), "status": .string("paused"), "issue": .string("Round limit reached."), "has_failed_invocation": .bool(false)])) {
                send(ev)
            }
            Thread.sleep(forTimeInterval: 0.6)
        }
        ready2.wait()
        let waitFailed = try #require(CtrlxCLI.parseAsRoot(["wait", "workflow", runUUID, "--until", "failed", "--timeout", "0.25", "--socket", sock2]) as? WaitWorkflowCommand)
        do {
            try waitFailed.run()
            Issue.record("Expected non-failure issues not to trigger --until failed")
        } catch let code as ExitCode {
            #expect(code.rawValue == 124)
        }
    }

    @Test
    func workflowAliasesParseCleanlyAndShortcutsAbortOnReadFailureOrHideAllCatalogItems() throws {
        // R32: documented Workflow CLI aliases parse and produce exact payloads
        let runID = UUID().uuidString
        let invID = UUID().uuidString
        let textCmd = try #require(CtrlxCLI.parseAsRoot(["workflow", "text", runID, "--invocation", invID, "--kind", "input"]) as? WorkflowTextCommand)
        let textParams = try textCmd.parameters()
        #expect(textParams["invocation_id"]?.stringValue == invID && textParams["part"]?.stringValue == "input")

        let remindCmd = try #require(CtrlxCLI.parseAsRoot(["workflow", "remind", runID, "--revision", "2"]) as? WorkflowRemindCommand)
        #expect(try remindCmd.parameters()["invocation_id"] == nil)

        let bgCmd = try #require(CtrlxCLI.parseAsRoot(["workflow", "background-result", runID]) as? WorkflowBackgroundResultCommand)
        #expect(try bgCmd.parameters()["invocation_id"] == nil)

        let delCmd = try #require(CtrlxCLI.parseAsRoot(["workflow", "delete-run", runID]) as? WorkflowDeleteRunCommand)
        #expect(try delCmd.parameters()["revision"] == nil)

        let accCmd = try #require(CtrlxCLI.parseAsRoot(["workflow", "accept-background", runID, "--revision", "2", "--sha256", "deadbeef"]) as? WorkflowAcceptBackgroundCommand)
        #expect(try accCmd.parameters()["invocation_id"] == nil && accCmd.parameters()["sha256"]?.stringValue == "deadbeef")
        #expect(throws: (any Error).self) {
            _ = try CtrlxCLI.parseAsRoot(["workflow", "accept-background", runID, "--revision", "2"])
        }

        // R43: failed agent.inspect aborts with zero agent.model.shortcuts writes
        let sockErr = "/tmp/cx-r43-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockErr) }
        let fdErr = try bindUnixSocket(at: sockErr)
        defer { close(fdErr) }
        final class MethodLog: @unchecked Sendable {
            private let lock = NSLock()
            var methods: [String] = []
            var lastParams: [String: JSONValue] = [:]
            func record(_ req: JSONRPCRequest) {
                lock.lock()
                methods.append(req.method)
                lastParams = req.params
                lock.unlock()
            }
        }
        let errLog = MethodLog()
        let readyErr = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            readyErr.signal()
            let client = accept(fdErr, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            if let line = Self.readRequestLine(from: client), let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: line) {
                errLog.record(req)
                if var resp = try? JSONEncoder().encode(JSONRPCResponse(id: req.id, error: .init(code: "not_found", message: "Pane missing"))) {
                    resp.append(10)
                    resp.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
                }
            }
        }
        readyErr.wait()
        let hideOnErr = try #require(CtrlxCLI.parseAsRoot(["agent", "model", "shortcuts", "hide", "--model", "m1", "--pane", "%1", "--socket", sockErr, "--json"]) as? AgentModelShortcutsCommand)
        #expect(throws: ExitCode.self) { try hideOnErr.run() }
        #expect(errLog.methods == ["agent.inspect"])

        // R44: hide without --model/--effort fetches agent.model.list and hides entire catalog
        let sockHide = "/tmp/cx-r44-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockHide) }
        let fdHide = try bindUnixSocket(at: sockHide)
        defer { close(fdHide) }
        let hideLog = MethodLog()
        let readyHide = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            readyHide.signal()
            for _ in 0..<4 {
                let client = accept(fdHide, nil, nil)
                guard client >= 0 else { break }
                if let line = Self.readRequestLine(from: client), let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: line) {
                    hideLog.record(req)
                    let resp: JSONRPCResponse = switch req.method {
                    case "system.capabilities":
                        .init(id: req.id, result: ["methods": .array([.string("agent.inspect"), .string("agent.model.list"), .string("agent.model.shortcuts")])])
                    case "agent.inspect":
                        .init(id: req.id, result: ["model_shortcuts": .object(["hidden_models": .array([]), "hidden_efforts": .array([])])])
                    case "agent.model.list":
                        .init(id: req.id, result: [
                            "models": .array([
                                .object(["id": .string("gpt-5.4"), "name": .string("GPT-5.4"), "efforts": .array([.string("low"), .string("high")])]),
                                .object(["id": .string("gpt-5.3"), "name": .string("GPT-5.3"), "efforts": .array([.string("medium")])]),
                            ]),
                        ])
                    default:
                        .init(id: req.id, result: ["hidden_models": req.params["hidden_models"] ?? .array([]), "hidden_efforts": req.params["hidden_efforts"] ?? .array([])])
                    }
                    if var data = try? JSONEncoder().encode(resp) {
                        data.append(10)
                        data.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
                    }
                }
                close(client)
            }
        }
        readyHide.wait()
        let hideAll = try #require(CtrlxCLI.parseAsRoot(["agent", "model", "shortcuts", "hide", "--pane", "%1", "--socket", sockHide]) as? AgentModelShortcutsCommand)
        try hideAll.run()
        #expect(hideLog.methods == ["agent.inspect", "agent.model.list", "system.capabilities", "agent.model.shortcuts"])
        #expect(hideLog.lastParams["hidden_models"]?.arrayValue?.compactMap(\.stringValue) == ["gpt-5.3", "gpt-5.4"])
        #expect(hideLog.lastParams["hidden_efforts"]?.arrayValue?.compactMap(\.stringValue) == ["high", "low", "medium"])
    }

    // MARK: - Round 3 CLI Regressions: R32, R46, R52, R53, R54, R55, R57, R58, R59

    @Test
    func round3DesignParametersForWorkbenchFilesResourcesAndOrbiterParseConsistently() throws {
        // R32: workbench --ratio matches --split-ratio and rejects out-of-range ratios
        let wbRatio = try #require(CtrlxCLI.parseAsRoot(["workbench", "set-split", "--room", "work", "--left", "@1", "--right", "@2", "--ratio", "0.35"]) as? WorkbenchCommand)
        let wbSplit = try #require(CtrlxCLI.parseAsRoot(["workbench", "set-split", "--room", "work", "--left", "@1", "--right", "@2", "--split-ratio", "0.35"]) as? WorkbenchCommand)
        #expect(try wbRatio.parameters() == wbSplit.parameters())
        #expect(try wbRatio.parameters()["split_ratio"]?.doubleValue == 0.35)
        let wbBad = try #require(CtrlxCLI.parseAsRoot(["workbench", "set-split", "--room", "work", "--left", "@1", "--ratio", "0.95"]) as? WorkbenchCommand)
        #expect(throws: ValidationError.self) { _ = try wbBad.parameters() }

        // R46: files upload preserves trailing-slash directory intent locally and remotely
        let upLocal = try #require(CtrlxCLI.parseAsRoot(["files", "upload", "/tmp/a.txt", "--to", "/tmp/missing/"]) as? FilesUploadCommand)
        let upLocalParams = try upLocal.parameters()
        #expect(upLocalParams["to"]?.stringValue?.hasSuffix("/") == true)
        #expect(upLocalParams["to_is_directory"]?.boolValue == true)
        let upRemote = try #require(CtrlxCLI.parseAsRoot(["files", "upload", "/tmp/a.txt", "--to", "/remote/missing/", "--host", "pair-R"]) as? FilesUploadCommand)
        let upRemoteParams = try upRemote.parameters()
        #expect(upRemoteParams["to"]?.stringValue == "/remote/missing/")
        #expect(upRemoteParams["to_is_directory"]?.boolValue == true)

        // R53: files open accepts positional [path] as well as --path, rejects conflicts
        let roomUUID = UUID().uuidString
        let openPosRoom = try #require(CtrlxCLI.parseAsRoot(["files", "open", "/folder", "--room", roomUUID]) as? FilesOpenCommand)
        #expect(try openPosRoom.parameters()["path"]?.stringValue == "/folder" && openPosRoom.parameters()["room"]?.stringValue == roomUUID)
        let openPosPane = try #require(CtrlxCLI.parseAsRoot(["files", "open", "/remote/path", "--pane", "%7", "--host", "pair-R"]) as? FilesOpenCommand)
        #expect(try openPosPane.parameters()["path"]?.stringValue == "/remote/path" && openPosPane.parameters()["pane_id"]?.stringValue == "%7")
        let openConflict = try #require(CtrlxCLI.parseAsRoot(["files", "open", "/a", "--path", "/b", "--pane", "%7"]) as? FilesOpenCommand)
        #expect(throws: ValidationError.self) { _ = try openConflict.parameters() }

        // R54: all 7 resources subcommands accept design flags (--room, positional kind, --tab, --agent) and match legacy forms
        let tabUUID = UUID().uuidString
        let ag1 = try #require(CtrlxCLI.parseAsRoot(["resources", "agents", "--room", roomUUID]) as? ResourcesAgentsCommand)
        let ag2 = try #require(CtrlxCLI.parseAsRoot(["resources", "agents", roomUUID]) as? ResourcesAgentsCommand)
        #expect(try ag1.parameters() == ag2.parameters())

        let op1 = try #require(CtrlxCLI.parseAsRoot(["resources", "open", "files", "--room", roomUUID, "--location", "/repo"]) as? ResourcesOpenCommand)
        let op2 = try #require(CtrlxCLI.parseAsRoot(["resources", "open", roomUUID, "--kind", "files", "--location", "/repo"]) as? ResourcesOpenCommand)
        #expect(try op1.parameters() == op2.parameters())
        #expect(try op1.parameters()["kind"]?.stringValue == "files" && op1.parameters()["room_id"]?.stringValue == roomUUID)

        let sp1 = try #require(CtrlxCLI.parseAsRoot(["resources", "send-path", "--room", roomUUID, "--tab", tabUUID, "--path", "/f", "--agent", "ag-1"]) as? ResourcesSendPathCommand)
        let sp2 = try #require(CtrlxCLI.parseAsRoot(["resources", "send-path", roomUUID, "--tab-id", tabUUID, "--path", "/f", "--agent-id", "ag-1"]) as? ResourcesSendPathCommand)
        #expect(try sp1.parameters() == sp2.parameters())

        let au1 = try #require(CtrlxCLI.parseAsRoot(["resources", "authorize", "--room", roomUUID, "--kind", "files", "--tab", tabUUID, "--agent", "ag-1"]) as? ResourcesAuthorizeCommand)
        let au2 = try #require(CtrlxCLI.parseAsRoot(["resources", "authorize", roomUUID, "--kind", "files", "--tab-id", tabUUID, "--agent-id", "ag-1"]) as? ResourcesAuthorizeCommand)
        #expect(try au1.parameters() == au2.parameters())

        let rv1 = try #require(CtrlxCLI.parseAsRoot(["resources", "revoke", "--room", roomUUID, "--kind", "browser", "--tab", tabUUID]) as? ResourcesRevokeCommand)
        let rv2 = try #require(CtrlxCLI.parseAsRoot(["resources", "revoke", roomUUID, "--kind", "browser", "--tab-id", tabUUID]) as? ResourcesRevokeCommand)
        #expect(try rv1.parameters() == rv2.parameters())

        let rc1 = try #require(CtrlxCLI.parseAsRoot(["resources", "return-control", "--room", roomUUID, "--kind", "simulator", "--tab", tabUUID]) as? ResourcesReturnControlCommand)
        let rc2 = try #require(CtrlxCLI.parseAsRoot(["resources", "return-control", roomUUID, "--kind", "simulator", "--tab-id", tabUUID]) as? ResourcesReturnControlCommand)
        #expect(try rc1.parameters() == rc2.parameters())

        let cl1 = try #require(CtrlxCLI.parseAsRoot(["resources", "close-room", "--room", roomUUID]) as? ResourcesCloseRoomCommand)
        let cl2 = try #require(CtrlxCLI.parseAsRoot(["resources", "close-room", roomUUID]) as? ResourcesCloseRoomCommand)
        #expect(try cl1.parameters() == cl2.parameters())

        let conflictRes = try #require(CtrlxCLI.parseAsRoot(["resources", "agents", UUID().uuidString, "--room", roomUUID]) as? ResourcesAgentsCommand)
        #expect(throws: ValidationError.self) { _ = try conflictRes.parameters() }

        // R55 & R59: orbiter history --limit, optional read-only targets, and documented mutation flags
        let hist = try #require(CtrlxCLI.parseAsRoot(["orbiter", "history", "bot/\(roomUUID)", "--limit", "3"]) as? OrbiterHistoryCommand)
        #expect(try hist.parameters()["limit"]?.intValue == 3)
        let histZero = try #require(CtrlxCLI.parseAsRoot(["orbiter", "history", "bot/\(roomUUID)", "--limit", "0"]) as? OrbiterHistoryCommand)
        #expect(throws: ValidationError.self) { _ = try histZero.parameters() }

        let settingsNoID = try #require(CtrlxCLI.parseAsRoot(["orbiter", "settings"]) as? OrbiterSettingsCommand)
        #expect(settingsNoID.parameters()["id"] == nil)
        let draftNoMsg = try #require(CtrlxCLI.parseAsRoot(["orbiter", "draft", "bot/\(roomUUID)"]) as? OrbiterDraftCommand)
        #expect(try draftNoMsg.parameters()["message_id"] == nil)
        #expect(try CtrlxCLI.parseAsRoot(["orbiter", "prepare", "bot/\(roomUUID)", "--revision", "1"]) is OrbiterPrepareCommand)
        #expect(try CtrlxCLI.parseAsRoot(["orbiter", "clear-baseline", "bot/\(roomUUID)", "--revision", "2", "--expected-baseline", tabUUID]) is OrbiterClearBaselineCommand)

        // R57: files search <query> --path <dir> matches <dir> <query> locally and remotely
        let s1 = try #require(CtrlxCLI.parseAsRoot(["files", "search", "hi", "--path", "/workspace", "--mode", "name", "--hidden"]) as? FilesSearchCommand)
        let s2 = try #require(CtrlxCLI.parseAsRoot(["files", "search", "/workspace", "hi", "--mode", "name", "--hidden"]) as? FilesSearchCommand)
        #expect(try s1.parameters() == s2.parameters())
        let sRemote = try #require(CtrlxCLI.parseAsRoot(["files", "search", "hi", "--path", "/remote/dir", "--host", "pair-R"]) as? FilesSearchCommand)
        #expect(try sRemote.parameters()["path"]?.stringValue == "/remote/dir" && sRemote.parameters()["query"]?.stringValue == "hi")
        let sConflict = try #require(CtrlxCLI.parseAsRoot(["files", "search", "/a", "hi", "--path", "/b"]) as? FilesSearchCommand)
        #expect(throws: ValidationError.self) { _ = try sConflict.parameters() }

        // R58: local files repo-info keeps `path` workspace-relative (never expands into `/.../README.md`)
        let prevPane = ProcessInfo.processInfo.environment["TMUX_PANE"]
        setenv("TMUX_PANE", "%2", 1)
        defer {
            if let prevPane {
                setenv("TMUX_PANE", prevPane, 1)
            } else {
                unsetenv("TMUX_PANE")
            }
        }
        let repoProj = try #require(CtrlxCLI.parseAsRoot(["files", "repo-info", "README.md", "--project-dir", "."]) as? FilesRepoInfoCommand)
        let repoProjParams = repoProj.parameters()
        #expect(repoProjParams["path"]?.stringValue == "README.md")
        #expect(repoProjParams["project_directory"]?.stringValue?.hasPrefix("/") == true)
        #expect(repoProjParams["pane_id"] == nil) // explicit --project-dir is not overridden by $TMUX_PANE

        let repoPane = try #require(CtrlxCLI.parseAsRoot(["files", "repo-info", "docs/guide.md", "--pane", "%7"]) as? FilesRepoInfoCommand)
        let repoPaneParams = repoPane.parameters()
        #expect(repoPaneParams["path"]?.stringValue == "docs/guide.md")
        #expect(repoPaneParams["pane_id"]?.stringValue == "%7")
    }

    @Test
    func filesUploadStreamsProgressPastIdleBudgetFailsOnStallAndFallsBackOnOldHost() throws {
        // R52: healthy progress frames reset idle timeout past total budget; stall fails cleanly
        let sockOk = "/tmp/cx-r52-ok-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockOk) }
        let fdOk = try bindUnixSocket(at: sockOk)
        defer { close(fdOk) }
        let readyOk = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            readyOk.signal()
            let client = accept(fdOk, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var buf = [UInt8](repeating: 0, count: 4_096)
            _ = Darwin.read(client, &buf, buf.count)
            let encoder = JSONEncoder()
            func send(_ data: Data) {
                var frame = data
                frame.append(10)
                frame.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
            }
            if let hs = try? encoder.encode(JSONRPCResponse(id: "u1", result: ["streaming": .bool(true)], stream: true)) {
                send(hs)
            }
            // Send 4 progress frames spaced 0.08s apart (total ~0.32s > idleTimeout 0.2s)
            for idx in 1...4 {
                Thread.sleep(forTimeInterval: 0.08)
                if let ev = try? encoder.encode(JSONRPCStreamEvent(id: "u1", event: "upload.progress", seq: UInt64(idx), data: ["offset": .int(idx * 1_024), "total": .int(4_096)])) {
                    send(ev)
                }
            }
            if let done = try? encoder.encode(JSONRPCStreamEvent(id: "u1", event: "upload.complete", seq: 5, data: ["uploaded": .object(["offset": .int(4_096), "path": .string("/dst/a.bin")])])) {
                send(done)
            }
            if let end = try? encoder.encode(JSONRPCStreamEvent(id: "u1", event: "stream.end", reason: "completed")) {
                send(end)
            }
        }
        readyOk.wait()
        let cmdOk = try #require(CtrlxCLI.parseAsRoot(["files", "upload", "/tmp/a.bin", "--to", "/dst", "--idle-timeout", "0.2", "--socket", sockOk, "--json"]) as? FilesUploadCommand)
        try cmdOk.run()

        // Stall longer than --idle-timeout fails cleanly
        let sockStall = "/tmp/cx-r52-st-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockStall) }
        let fdStall = try bindUnixSocket(at: sockStall)
        defer { close(fdStall) }
        let readyStall = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            readyStall.signal()
            let client = accept(fdStall, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var buf = [UInt8](repeating: 0, count: 4_096)
            _ = Darwin.read(client, &buf, buf.count)
            if var hs = try? JSONEncoder().encode(JSONRPCResponse(id: "u2", result: ["streaming": .bool(true)], stream: true)) {
                hs.append(10)
                hs.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
            }
            Thread.sleep(forTimeInterval: 0.45)
        }
        readyStall.wait()
        let cmdStall = try #require(CtrlxCLI.parseAsRoot(["files", "upload", "/tmp/a.bin", "--to", "/dst", "--idle-timeout", "0.15", "--socket", sockStall, "--json"]) as? FilesUploadCommand)
        #expect(throws: ExitCode.self) { try cmdStall.run() }
    }

    @Test
    func filesUploadHandshakeRejectionEmitsSingleJSONErrorWithoutTransportError() throws {
        // R60: Handshake rejections (`host_offline`, `operator_only`) in `--json` mode must emit
        // exactly ONE JSON object preserving the real error code and exit non-zero (no second
        // `transport_error` object wrapping `ArgumentParser.ExitCode`).
        for (code, message) in [
            ("host_offline", "Paired Host 'Mac' (pair-1) is offline."),
            ("operator_only", "Managed Agents cannot execute remote file uploads."),
        ] {
            let sock = "/tmp/cx-r60-\(code)-\(UUID().uuidString.prefix(6)).sock"
            defer { try? FileManager.default.removeItem(atPath: sock) }
            let fd = try bindUnixSocket(at: sock)
            defer { close(fd) }
            let ready = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                ready.signal()
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                defer { close(client) }
                guard
                    let reqData = Self.readRequestLine(from: client),
                    let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: reqData) else { return }
                let resp = JSONRPCResponse(id: req.id, error: .init(code: code, message: message))
                if var encoded = try? JSONEncoder().encode(resp) {
                    encoded.append(10)
                    encoded.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
                }
            }
            ready.wait()

            let cmd = try #require(CtrlxCLI.parseAsRoot([
                "files", "upload", "/tmp/sample.bin", "--to", "/remote/upload",
                "--host", "pair-1", "--socket", sock, "--json",
            ]) as? FilesUploadCommand)

            let (output, threwExitCode) = try captureStdout {
                do {
                    try cmd.run()
                    return false
                } catch let exitCode as ExitCode {
                    #expect(exitCode == .failure)
                    return true
                }
            }
            #expect(threwExitCode)
            let lines = output
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map(String.init)
            #expect(lines.count == 1)
            let decoded = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(lines[0].utf8))
            #expect(!decoded.ok)
            #expect(decoded.error?.code == code)
            #expect(decoded.error?.message == message)
            #expect(!output.contains("transport_error"))
        }
    }

    @Test
    func orbiterHistoryCLIAcceptsBoundedMultiPageResponsesUnderOneMiB() throws {
        // R62 CLI-side check: paginated `orbiter history --limit 6` + `--ending-at` responses
        // bounded below 1 MiB succeed cleanly through `OrbiterHistoryCommand` & `SocketClient`.
        let sock = "/tmp/cx-r62-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sock) }
        let fd = try bindUnixSocket(at: sock)
        defer { close(fd) }
        let cursor = UUID().uuidString
        let payload760K = String(repeating: "z", count: 760 * 1_024)
        let ready = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            ready.signal()
            for _ in 0..<2 {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                defer { close(client) }
                guard
                    let reqData = Self.readRequestLine(from: client),
                    let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: reqData) else { continue }
                let hasCursor = req.params["ending_at"]?.stringValue == cursor
                let result: [String: JSONValue] = [
                    "snapshot": .object([
                        "conversationID": .string("bot/large"),
                        "olderPageEndID": hasCursor ? .null : .string(cursor),
                        "messages": .array([
                            .object(["id": .string(UUID().uuidString), "text": .string("q"), "answer": .string(payload760K)]),
                        ]),
                    ]),
                ]
                let resp = JSONRPCResponse(id: req.id, result: result)
                if var encoded = try? JSONEncoder().encode(resp) {
                    encoded.append(10)
                    encoded.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
                }
            }
        }
        ready.wait()

        let page1 = try #require(CtrlxCLI.parseAsRoot(["orbiter", "history", "bot/large", "--limit", "6", "--socket", sock, "--json"]) as? OrbiterHistoryCommand)
        let (out1, _) = try captureStdout { try page1.run()
            return true
        }
        let decoded1 = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(out1.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        #expect(decoded1.ok)

        let page2 = try #require(CtrlxCLI.parseAsRoot(["orbiter", "history", "bot/large", "--limit", "6", "--ending-at", cursor, "--socket", sock, "--json"]) as? OrbiterHistoryCommand)
        let (out2, _) = try captureStdout {
            try page2.run()
            return true
        }
        let decoded2 = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(out2.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        #expect(decoded2.ok)

        // Single oversized-stub page (with remote_host envelope) followed by older page under `--limit 1 --host`
        let sockSingle = "/tmp/cx-r62-one-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockSingle) }
        let fdSingle = try bindUnixSocket(at: sockSingle)
        defer { close(fdSingle) }
        let olderID = UUID().uuidString
        let stubID = UUID().uuidString
        let readySingle = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            readySingle.signal()
            for _ in 0..<2 {
                let client = accept(fdSingle, nil, nil)
                guard client >= 0 else { continue }
                defer { close(client) }
                guard
                    let reqData = Self.readRequestLine(from: client),
                    let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: reqData) else { continue }
                let isOlder = req.params["ending_at"]?.stringValue == olderID
                let result: [String: JSONValue] = [
                    "remote_host": .object(["pair_id": .string("pair-1"), "name": .string("Remote")]),
                    "snapshot": .object([
                        "conversationID": .string("bot/slash"),
                        "olderPageEndID": isOlder ? .null : .string(olderID),
                        "messages": .array([
                            isOlder
                                ? .object(["id": .string(olderID), "text": .string("q1"), "answer": .string("ok")])
                                : .object([
                                    "id": .string(stubID),
                                    "text": .string("q2"),
                                    "issue": .string("This reply exceeds the CLI history frame limit. Open the Agent tab to read its full reply."),
                                    "isVerifiedBotReply": .bool(true),
                                ]),
                        ]),
                    ]),
                ]
                let resp = JSONRPCResponse(id: req.id, result: result)
                if var encoded = try? JSONEncoder().encode(resp) {
                    encoded.append(10)
                    encoded.withUnsafeBytes { _ = Darwin.write(client, $0.baseAddress, $0.count) }
                }
            }
        }
        readySingle.wait()

        let singleP1 = try #require(CtrlxCLI.parseAsRoot(["orbiter", "history", "bot/slash", "--limit", "1", "--host", "pair-1", "--socket", sockSingle, "--json"]) as? OrbiterHistoryCommand)
        let (sOut1, _) = try captureStdout {
            try singleP1.run()
            return true
        }
        let sDec1 = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(sOut1.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        #expect(sDec1.ok)

        let singleP2 = try #require(CtrlxCLI.parseAsRoot(["orbiter", "history", "bot/slash", "--limit", "1", "--ending-at", olderID, "--host", "pair-1", "--socket", sockSingle, "--json"]) as? OrbiterHistoryCommand)
        let (sOut2, _) = try captureStdout {
            try singleP2.run()
            return true
        }
        let sDec2 = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(sOut2.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        #expect(sDec2.ok)
    }

    // MARK: - Helpers

    private func captureStdout<T>(_ body: () throws -> T) throws -> (output: String, result: T) {
        fflush(stdout)
        var pipeFDs: [Int32] = [-1, -1]
        #expect(pipe(&pipeFDs) == 0)
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]
        let savedStdout = dup(STDOUT_FILENO)
        #expect(savedStdout >= 0)
        var collected = Data()
        let readerDone = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var buf = [UInt8](repeating: 0, count: 4_096)
            while true {
                let n = Darwin.read(readFD, &buf, buf.count)
                if n <= 0 {
                    break
                }
                collected.append(contentsOf: buf.prefix(n))
            }
            close(readFD)
            readerDone.signal()
        }
        dup2(writeFD, STDOUT_FILENO)
        close(writeFD)
        let result: T
        do {
            result = try body()
        } catch {
            fflush(stdout)
            dup2(savedStdout, STDOUT_FILENO)
            close(savedStdout)
            readerDone.wait()
            throw error
        }
        fflush(stdout)
        dup2(savedStdout, STDOUT_FILENO)
        close(savedStdout)
        readerDone.wait()
        return (String(decoding: collected, as: UTF8.self), result)
    }

    private static func readRequestLine(from fd: Int32) -> Data? {
        var collected = Data()
        var byte: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &byte, 1)
            if n == 1 {
                if byte == 10 {
                    return collected
                }
                collected.append(byte)
                continue
            }
            if n < 0, errno == EINTR {
                continue
            }
            return collected.isEmpty ? nil : collected
        }
    }

    private func bindUnixSocket(at path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        path.withCString { ptr in
            withUnsafeMutablePointer(to: &addr.sun_path) { sunPath in
                UnsafeMutableRawPointer(sunPath).copyMemory(from: ptr, byteCount: path.utf8.count + 1)
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(rc == 0)
        #expect(listen(fd, 4) == 0)
        return fd
    }
}

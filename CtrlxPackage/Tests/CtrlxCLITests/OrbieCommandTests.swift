import ArgumentParser
import Foundation
import Testing
@testable import CtrlxCLI

struct OrbieCommandTests {
    @Test
    func targetedForkRequiresLiveIdentityAndNeverSendsInput() throws {
        let id = "\(UUID())/\(UUID())", conversation = UUID(), request = UUID()
        let args = ["orbie", "agents", "fork", id, "--runtime-id", "runtime", "--conversation-id", conversation.uuidString, "--request-id", request.uuidString, "--directory", "/project", "--title", "Fix"]
        let fork = try #require(CtrlxCLI.parseAsRoot(args) as? OrbieAgentsForkCommand)
        #expect(fork.method == "orbie.agents.fork")
        #expect(try fork.parameters() == [
            "id": .string(id), "conversationID": .string(conversation.uuidString), "runtimeID": .string("runtime"),
            "requestID": .string(request.uuidString), "directory": .string("/project"), "title": .string("Fix"),
        ])
        #expect(throws: (any Error).self) { try CtrlxCLI.parseAsRoot(args + ["--goal", "do it"]) }
        let override = try OrbieAgentsForkCommand.parse(Array(args.dropFirst(3)) + ["--pane", "%1"])
        #expect(throws: ValidationError.self) { try override.run() }
        let invalid = try OrbieAgentsForkCommand.parse(["creation/\(UUID())"] + Array(args.dropFirst(4)))
        #expect(throws: ValidationError.self) { try invalid.parameters() }
        let native = try OrbieAgentsForkCommand.parse(args.dropFirst(3).map { $0 == conversation.uuidString ? "ses_123" : $0 })
        #expect(try native.parameters()["conversationID"] == .string("ses_123"))
    }

    @Test
    func removedTemplateCommandsFailAndStartAcceptsPresetOptionsAndRoomID() throws {
        #expect(throws: (any Error).self) { try CtrlxCLI.parseAsRoot(["orbie", "workflows", "templates"]) }
        #expect(throws: (any Error).self) { try CtrlxCLI.parseAsRoot(["orbie", "workflows", "template", "release"]) }
        #expect(throws: (any Error).self) { try CtrlxCLI.parseAsRoot(["orbie", "workflows", "approve"]) }

        let defID = UUID(), requestID = UUID(), roomID = UUID()
        let base = [defID.uuidString, "--revision", "8", "--request-id", requestID.uuidString, "--expires-at", "2026-12-31T00:00:00Z"]
        let withCommitAndRoom = try OrbieWorkflowsStartCommand.parse(base + ["--commit", "--room-id", roomID.uuidString])
        let commitParams = try withCommitAndRoom.parameters()
        #expect(commitParams["commit"] == .bool(true))
        #expect(commitParams["roomID"] == .string(roomID.uuidString))

        let withPublish = try OrbieWorkflowsStartCommand.parse(base + ["--publish", "--no-artifacts"])
        let publishParams = try withPublish.parameters()
        #expect(publishParams["publish"] == .bool(true))
        #expect(publishParams["requiresArtifacts"] == .bool(false))

        let noArtifactsWithoutPublish = try OrbieWorkflowsStartCommand.parse(base + ["--no-artifacts"])
        #expect(throws: ValidationError.self) { try noArtifactsWithoutPublish.parameters() }
        let mixed = try OrbieWorkflowsStartCommand.parse(base + ["--commit", "--publish"])
        #expect(throws: ValidationError.self) { try mixed.parameters() }
    }

    @Test
    func pendingDelegationsUseOnlyPagination() throws {
        let page = try #require(CtrlxCLI.parseAsRoot(["orbie", "agents", "pending", "--limit", "4", "--offset", "8"]) as? OrbieAgentsPendingCommand)
        #expect(page.method == "orbie.agents.pending")
        #expect(try page.parameters() == ["limit": .int(4), "offset": .int(8)])
        let invalid = try OrbieAgentsPendingCommand.parse(["--limit", "13"])
        #expect(throws: ValidationError.self) { try invalid.parameters() }
        let override = try OrbieAgentsPendingCommand.parse(["--pane", "%2"])
        #expect(throws: ValidationError.self) { try override.run() }
    }

    @Test
    func tabListingAndHistoryAreReadOnlyAndUseSeparateCursors() throws {
        let list = try #require(CtrlxCLI.parseAsRoot(["orbie", "tabs", "list", "--room", "notes", "--offset", "12"]) as? OrbieTabsListCommand)
        #expect(try list.parameters() == ["room": .string("notes"), "limit": .int(12), "offset": .int(12)])
        let invalid = try OrbieTabsListCommand.parse(["--pane", "%1"])
        #expect(throws: ValidationError.self) { try invalid.parameters() }
        let id = "\(UUID())/\(UUID())", before = UUID()
        let args = [id, "--conversation-id", "native", "--runtime-id", "rt"]
        let content = try #require(CtrlxCLI.parseAsRoot(["orbie", "tabs", "content"] + args + ["--before", before.uuidString]) as? OrbieTabsContentCommand)
        #expect(try content.parameters() == ["id": .string(id), "conversationID": .string("native"), "runtimeID": .string("rt"), "limit": .int(6), "before": .string(before.uuidString)])
        let tooMany = try OrbieTabsContentCommand.parse(args + ["--limit", "13"])
        #expect(throws: ValidationError.self) { try tooMany.parameters() }
        #expect(throws: (any Error).self) { try CtrlxCLI.parseAsRoot(["orbie", "search"]) }
    }

    @Test
    func delegationUsesExplicitExistingOrNewTarget() throws {
        let request = UUID(), parent = UUID()
        let args = ["orbie", "agents", "delegate", "--request-id", request.uuidString, "--parent-message-id", parent.uuidString, "--directory", "/Notes", "--text", "task", "--notify"]
        let new = try #require(CtrlxCLI.parseAsRoot(args + ["--title", "Audio", "--plugin-id", "codex"]) as? OrbieAgentsDelegateCommand)
        let p = try new.parameters()
        #expect(p["requestID"] == .string(request.uuidString) && p["parentMessageID"] == .string(parent.uuidString))
        #expect(p["notify"] == .bool(true) && p["summarize"] == .bool(true))
        for flag in ["--summarize", "--no-summarize"] {
            let explicit = try #require(CtrlxCLI.parseAsRoot(args + ["--title", "Audio", "--plugin-id", "codex", flag]) as? OrbieAgentsDelegateCommand)
            #expect(try explicit.parameters()["summarize"] == .bool(flag == "--summarize"))
        }
        let existing = try #require(CtrlxCLI.parseAsRoot(args + ["--id", "\(UUID())/\(UUID())", "--runtime-id", "runtime", "--conversation-id", "native"]) as? OrbieAgentsDelegateCommand)
        #expect(try existing.parameters()["runtimeID"] == .string("runtime"))
        let unresolved = try OrbieAgentsDelegateCommand.parse(Array(args.dropFirst(3)) + ["--id", "creation/\(UUID())", "--runtime-id", "runtime", "--conversation-id", "native"])
        #expect(throws: ValidationError.self) { try unresolved.parameters() }
        let mixed = try OrbieAgentsDelegateCommand.parse(Array(args.dropFirst(3)) + ["--title", "new", "--plugin-id", "codex", "--runtime-id", "old"])
        #expect(throws: ValidationError.self) { try mixed.parameters() }
    }

    @Test
    func workflowStartOverridesAreExplicitAndKeepTheRetryID() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let role = UUID(), host = UUID(), window = UUID(), pane = UUID(), request = UUID()
        let binding = directory.appendingPathComponent("roles.json"), task = directory.appendingPathComponent("task.txt")
        try JSONEncoder().encode([role.uuidString: ["hostID": host.uuidString, "windowID": window.uuidString, "paneID": pane.uuidString]]).write(to: binding)
        try Data("New initial task".utf8).write(to: task)
        let args = [UUID().uuidString, "--revision", "2", "--request-id", request.uuidString, "--expires-at", "2026-12-06T00:00:00Z"]
        let command = try OrbieWorkflowsStartCommand.parse(args + ["--task-file", task.path, "--bindings", binding.path])
        let values = try command.parameters()
        #expect(values["requestID"] == .string(request.uuidString))
        #expect(values["initialInput"] == .object(["text": .string("New initial task"), "attachmentIDs": .array([])]))
        #expect(values["roleBindings"] == .object([role.uuidString: .object(["hostID": .string(host.uuidString), "windowID": .string(window.uuidString), "paneID": .string(pane.uuidString)])]))
        let entry: [String: JSONValue] = [
            "id": .string("\(host)/\(pane)"), "target": .object(["hostID": .string(host.uuidString), "windowID": .string(window.uuidString), "paneID": .string(pane.uuidString)]),
            "runtimeID": .string("rt"), "instanceID": .string(UUID().uuidString), "conversationID": .string(""),
            "project": .string("/project"), "title": .string("Dev"), "pluginID": .string("codex"), "associated": .bool(false), "state": .string("ready"),
        ]
        try JSONEncoder().encode([role.uuidString: entry]).write(to: binding)
        #expect(try command.parameters()["roleBindings"] == .object([role.uuidString: .object(entry)]))
        try JSONEncoder().encode([role.uuidString: entry.filter { $0.key != "runtimeID" }]).write(to: binding)
        #expect(throws: ValidationError.self) { try command.parameters() }
        let invalid = try OrbieWorkflowsStartCommand.parse(args + ["--task", "inline", "--task-file", task.path])
        #expect(throws: ValidationError.self) { try invalid.parameters() }

        let otherRole = UUID()
        let launchFile = directory.appendingPathComponent("launch.json")
        try JSONEncoder().encode([
            otherRole.uuidString: ["pluginID": "codex", "destination": "followBoundRole"],
        ]).write(to: launchFile)
        try JSONEncoder().encode([role.uuidString: ["hostID": host.uuidString, "windowID": window.uuidString, "paneID": pane.uuidString]]).write(to: binding)
        let combined = try OrbieWorkflowsStartCommand.parse(args + ["--bindings", binding.path, "--launch-specs", launchFile.path])
        let combinedParams = try combined.parameters()
        #expect(combinedParams["roleLaunchSpecs"] == .object([
            otherRole.uuidString: .object(["pluginID": .string("codex"), "destination": .string("followBoundRole")]),
        ]))

        // Overlapping role UUID between --bindings and --launch-specs is rejected client-side.
        try JSONEncoder().encode([
            role.uuidString: ["pluginID": "codex", "destination": "followBoundRole"],
        ]).write(to: launchFile)
        #expect(throws: ValidationError.self) { try combined.parameters() }
    }

    @Test
    func builtInVocabularyCommandsKeepBothStableIDsAndRejectTargetOverrides() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"sourceID":"selection","terms":["Orbie"]}"#.utf8).write(to: file)
        let request = UUID(), message = UUID()
        let command = try #require(CtrlxCLI.parseAsRoot(["orbie", "vocabulary", "collect", "--request-id", request.uuidString, "--message-id", message.uuidString, "--plugin-id", "codex", "--file", file.path]) as? OrbieVocabularyCollectCommand)
        let p = try command.parameters()
        #expect(p["requestID"] == .string(request.uuidString) && p["messageID"] == .string(message.uuidString))
        #expect(p["input"] == .object(["sourceID": .string("selection"), "terms": .array([.string("Orbie")])]))
        let apply = try OrbieVocabularyApplyResultCommand.parse(["\(UUID())/\(UUID())", "--message-id", message.uuidString])
        #expect(try apply.parameters()["messageID"] == .string(message.uuidString))
        let preset = try #require(CtrlxCLI.parseAsRoot(["orbie", "vocabulary", "preset"]) as? OrbieVocabularyPresetCommand)
        #expect(preset.method == "orbie.vocabulary.preset")
        let overridden = try OrbieVocabularyPresetCommand.parse(["--pane", "%1"])
        #expect(throws: ValidationError.self) { try overridden.run() }
        #expect(throws: (any Error).self) { try OrbieVocabularyCollectCommand.parse(["--request-id", request.uuidString, "--plugin-id", "codex", "--file", file.path]) }
    }

    @Test
    func firstSendAllowsOnlyExplicitEmptyConversationAndAssociationStillRequiresNativeID() throws {
        let id = "\(UUID())/\(UUID())"
        let send = try OrbieAgentsSendCommand.parse([id, "--conversation-id", "", "--runtime-id", "runtime", "--message-id", UUID().uuidString, "--text", "First task"])
        #expect(try send.parameters()["conversationID"] == .string(""))
        let associate = try OrbieAgentsAssociateCommand.parse([id, "--conversation-id", "", "--runtime-id", "runtime"])
        #expect(throws: (any Error).self) { try associate.parameters() }
        let invalid = try OrbieAgentsSendCommand.parse([id, "--conversation-id", "fake", "--runtime-id", "runtime", "--message-id", UUID().uuidString, "--text", "First task"])
        #expect(throws: (any Error).self) { try invalid.parameters() }
    }

    @Test
    func vocabularyCommandsPreserveCollectionAndBoundFileInput() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{\"sourceID\":\"explicit-1\"}".utf8).write(to: url)
        #expect(throws: (any Error).self) { try CtrlxCLI.parseAsRoot(["orbie", "vocabulary", "apply", "--file", url.path]) }
        let collect = try OrbieVocabularyCollectCommand.parse(["--request-id", UUID().uuidString, "--message-id", UUID().uuidString, "--plugin-id", "codex", "--file", url.path])
        #expect(try collect.parameters()["input"] == .object(["sourceID": .string("explicit-1")]))
        try Data(repeating: 32, count: 32_001).write(to: url)
        #expect(throws: (any Error).self) { try collect.parameters() }
        let snapshot = try OrbieVocabularySnapshotCommand.parse(["--directory", "/project"])
        #expect(try snapshot.parameters()["directory"] == .string("/project"))
        let invalid = try OrbieVocabularySnapshotCommand.parse(["--directory", "relative"])
        #expect(throws: (any Error).self) { try invalid.parameters() }
    }

    @Test
    func readOnlyCommandsPreserveFiltersAndTaskIDs() throws {
        let list = try #require(CtrlxCLI.parseAsRoot(["orbie", "agents", "list", "--query", "音频 project", "--limit", "3", "--since", "2026-11-12T00:00:00Z"]) as? OrbieAgentsListCommand)
        let params = try list.parameters()
        #expect(params["query"] == .string("音频 project") && params["limit"] == .int(3))
        let id = "\(UUID())/\(UUID())"
        let show = try #require(CtrlxCLI.parseAsRoot(["orbie", "agents", "show", id]) as? OrbieAgentsShowCommand)
        #expect(try show.parameters() == ["id": .string(id)])
        #expect(throws: (any Error).self) { try CtrlxCLI.parseAsRoot(["orbie", "agents", "send", id]) }
    }

    @Test(arguments: ["--pane", "--window", "--session"])
    func targetOverridesCannotSelectAnotherAgent(flag: String) throws {
        let list = try OrbieAgentsListCommand.parse([flag, "%1"])
        let show = try OrbieAgentsShowCommand.parse(["\(UUID())/\(UUID())", flag, "%1"])
        #expect(throws: (any Error).self) { try list.parameters() }
        #expect(throws: (any Error).self) { try show.parameters() }
    }

    @Test(arguments: [["--limit", "0"], ["--limit", "13"], ["--since", "yesterday"], ["--query", String(repeating: "猫", count: 86)]])
    func invalidQueriesFailBeforeConnecting(arguments: [String]) throws {
        let command = try OrbieAgentsListCommand.parse(arguments)
        #expect(throws: (any Error).self) { try command.parameters() }
    }

    @Test
    func managementCommandsRetainRequestIdentityAndRevision() throws {
        let id = "\(UUID())/\(UUID())", conversation = UUID().uuidString, message = UUID()
        let send = try OrbieAgentsSendCommand.parse([id, "--conversation-id", conversation, "--runtime-id", "runtime", "--message-id", message.uuidString, "--text", "Do the task"])
        #expect(try send.parameters()["messageID"] == .string(message.uuidString))
        #expect(try send.parameters()["conversationID"] == .string(conversation))
        let run = UUID(), token = UUID()
        let start = try OrbieWorkflowsStartCommand.parse([run.uuidString, "--revision", "3", "--request-id", token.uuidString, "--expires-at", "2026-12-01T00:00:00Z"])
        #expect(try start.parameters()["revision"] == .int(3))
        #expect(try start.parameters()["requestID"] == .string(token.uuidString))
        #expect(throws: (any Error).self) { try OrbieWorkflowsStartCommand.parse([run.uuidString, "--revision", "3"]) }
        #expect(throws: (any Error).self) { try OrbieAgentsSendCommand.parse([id, "--text", "task"]) }
        let restore = try OrbieAgentsRestoreCommand.parse(["creation/\(token)"])
        #expect(try restore.parameters()["id"] == .string("creation/\(token)"))
    }

    @Test
    func workflowStartKeepsParentAndSummaryPreference() throws {
        let parent = UUID(), request = UUID(), definition = UUID()
        let args = [definition.uuidString, "--revision", "1", "--request-id", request.uuidString, "--expires-at", "2027-01-01T00:00:00Z", "--parent-message-id", parent.uuidString, "--no-summarize"]
        let command = try OrbieWorkflowsStartCommand.parse(args)
        let params = try command.parameters()
        #expect(params["parentMessageID"] == .string(parent.uuidString))
        #expect(params["summarize"] == .bool(false))
    }

    @Test
    func enginesCommandParsesModelAndFilterFlags() throws {
        let basic = try #require(CtrlxCLI.parseAsRoot(["orbie", "engines"]) as? OrbieEnginesCommand)
        #expect(basic.method == "orbie.engines")
        #expect(try basic.parameters().isEmpty)

        let full = try #require(CtrlxCLI.parseAsRoot(["orbie", "engines", "--models", "--plugin-id", "codex", "--provider-id", "openai", "--refresh"]) as? OrbieEnginesCommand)
        #expect(try full.parameters() == [
            "includeModels": .bool(true),
            "pluginID": .string("codex"),
            "providerID": .string("openai"),
            "refresh": .bool(true),
        ])

        let providerWithoutPlugin = try OrbieEnginesCommand.parse(["--provider-id", "openai"])
        #expect(throws: ValidationError.self) { try providerWithoutPlugin.parameters() }

        let targetOverride = try OrbieEnginesCommand.parse(["--pane", "%1"])
        #expect(throws: ValidationError.self) { try targetOverride.parameters() }
    }

    @Test
    func delegateAndCreateAcceptLaunchModelAndEffortOnlyForNewAgents() throws {
        let request = UUID(), parent = UUID()
        let delegateArgs = [
            "orbie", "agents", "delegate",
            "--request-id", request.uuidString,
            "--parent-message-id", parent.uuidString,
            "--directory", "/repo",
            "--text", "Refactor parser",
            "--title", "Parser",
            "--plugin-id", "codex",
            "--model", "gpt-5.4",
            "--effort", "high",
        ]
        let delegate = try #require(CtrlxCLI.parseAsRoot(delegateArgs) as? OrbieAgentsDelegateCommand)
        let dp = try delegate.parameters()
        #expect(dp["model"] == .string("gpt-5.4") && dp["effort"] == .string("high"))

        let effortWithoutModel = try OrbieAgentsDelegateCommand.parse(Array(delegateArgs.dropFirst(3)).filter { $0 != "--model" && $0 != "gpt-5.4" })
        #expect(throws: ValidationError.self) { try effortWithoutModel.parameters() }

        let existingWithModel = try OrbieAgentsDelegateCommand.parse([
            "--request-id", request.uuidString,
            "--parent-message-id", parent.uuidString,
            "--directory", "/repo",
            "--text", "Follow up",
            "--id", "\(UUID())/\(UUID())",
            "--runtime-id", "rt",
            "--conversation-id", "native",
            "--model", "gpt-5.4",
        ])
        #expect(throws: ValidationError.self) { try existingWithModel.parameters() }

        let create = try #require(CtrlxCLI.parseAsRoot([
            "orbie", "agents", "create",
            "--request-id", request.uuidString,
            "--title", "Reviewer",
            "--goal", "Review PR",
            "--directory", "/repo",
            "--plugin-id", "claude-code",
            "--model", "opus",
            "--effort", "high",
        ]) as? OrbieAgentsCreateCommand)
        let cp = try create.parameters()
        #expect(cp["model"] == .string("opus") && cp["effort"] == .string("high"))

        let createEffortOnly = try OrbieAgentsCreateCommand.parse([
            "--request-id", request.uuidString,
            "--title", "Reviewer",
            "--goal", "Review PR",
            "--directory", "/repo",
            "--plugin-id", "claude-code",
            "--effort", "high",
        ])
        #expect(throws: ValidationError.self) { try createEffortOnly.parameters() }
    }

    @Test
    func orbieWorkflowsStartParsesAndValidatesMaxRoundsBounds() throws {
        let defID = UUID().uuidString
        let reqID = UUID().uuidString
        let roomID = UUID().uuidString
        let expiresAt = "2030-01-01T00:00:00Z"
        let maxAllowed = Int(Int32.max)

        for rounds in [1, 5, maxAllowed] {
            let parsed = try #require(CtrlxCLI.parseAsRoot([
                "orbie", "workflows", "start", defID,
                "--revision", "8",
                "--request-id", reqID,
                "--expires-at", expiresAt,
                "--room-id", roomID,
                "--max-rounds", "\(rounds)",
            ]) as? OrbieWorkflowsStartCommand)
            let params = try parsed.parameters()
            #expect(params["maximumRounds"] == .int(rounds))
        }

        let omitted = try #require(CtrlxCLI.parseAsRoot([
            "orbie", "workflows", "start", defID,
            "--revision", "8",
            "--request-id", reqID,
            "--expires-at", expiresAt,
            "--room-id", roomID,
        ]) as? OrbieWorkflowsStartCommand)
        #expect(try omitted.parameters()["maximumRounds"] == nil)

        for invalid in ["0", "-1", "\(maxAllowed + 1)"] {
            let parsed = try OrbieWorkflowsStartCommand.parse([
                defID,
                "--revision", "8",
                "--request-id", reqID,
                "--expires-at", expiresAt,
                "--room-id", roomID,
                "--max-rounds=\(invalid)",
            ])
            #expect(throws: ValidationError.self) {
                _ = try parsed.parameters()
            }
        }
    }
}

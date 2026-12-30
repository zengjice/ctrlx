import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityModelTests {
    private let catalog = """
    gemini-4-neon-high\tGemini 4 Neon (High)
    gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)
    gemini-4-neon-medium\tGemini 4 Neon (Medium)
    gemini-4-neon-low\tGemini 4 Neon (Low)
    gemini-4-carbon-medium\tGemini 4 Carbon (Medium)
    gemini-4-carbon-high\tGemini 4 Carbon (High)
    gemini-4-carbon-low\tGemini 4 Carbon (Low)
    gemini-pro-orchestrator-neon\tOrchestrator (Neon)
    """

    @Test("Native variants become separate model and effort choices with stable model identities")
    func groups() throws {
        let models = try AntigravityPluginCore.parseModels(catalog)
        #expect(models.map(\.name) == ["Gemini 4 Neon", "Gemini 4 Carbon", "Orchestrator (Neon)"])
        #expect(models[0].id == "gemini-4-neon-low")
        #expect(models[0].efforts == ["low", "medium", "high", "xhigh"])
        #expect(models[0].defaultEffort == "high")
        #expect(models[1].efforts == ["low", "medium", "high"])
        #expect(models[1].defaultEffort == "medium")
        #expect(models[2].efforts.isEmpty && models[2].defaultEffort == nil)
        let reversed = try AntigravityPluginCore.parseModels(catalog.components(separatedBy: "\n").reversed().joined(separator: "\n"))
        #expect(Set(reversed.map(\.id)) == Set(models.map(\.id)))
    }

    @Test("Only documented effort suffixes shared by both ID and label are grouped")
    func unknownVariants() throws {
        let models = try AntigravityPluginCore.parseModels("other-id\tOther (High)\ncustom-turbo\tCustom (Turbo)\n")
        #expect(models.map(\.name) == ["Other (High)", "Custom (Turbo)"])
        #expect(models.allSatisfy { $0.efforts.isEmpty })
        #expect(throws: AgentModelError.self) {
            try AntigravityPluginCore.parseModels("same-high\tFirst (High)\nsame-low\tSecond (Low)\n")
        }
    }

    @Test("Native idle and working status lines identify the current model and effort", arguments: [
        "? for shortcuts                          Gemini 4 Neon · xhigh",
        "auto · Gemini 4 Neon · xhigh",
        "esc to cancel                   auto · Gemini 4 Neon · xhigh",
        "Gemini 4 Neon (XHigh)",
    ])
    func status(line: String) throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        #expect(core.modelSelection(lines: ["body", line, ""], models: models) == .init(model: "gemini-4-neon-low", effort: "xhigh"))
        #expect(core.modelSelection(lines: ["auto · Orchestrator (Neon)"], models: models) == .init(model: "gemini-pro-orchestrator-neon", effort: nil))
    }

    @Test("Body text, unsupported effort and native pickers cannot confirm a selection")
    func unconfirmed() throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        for lines in [
            ["Switch to Gemini 4 Neon (High)"],
            ["auto · Gemini 4 Neon · max"],
            ["auto · Gemini 4 Neon · high", "Unknown footer"],
            ["Switch Model", "Keyboard: ↑/↓ Navigate", "auto · Gemini 4 Neon · high"],
        ] {
            #expect(core.modelSelection(lines: lines, models: models) == nil)
        }
        #expect(core.modelSwitchIssue(lines: ["esc to cancel           auto · Gemini 4 Neon · high"], models: models) != nil)
        #expect(core.modelSwitchIssue(lines: ["? for shortcuts           Gemini 4 Neon · high"], models: models) == nil)
    }

    @Test("Changing model or effort submits a real catalog ID and verifies both fields", arguments: ["low", "medium", "high", "xhigh"])
    func change(effort: String) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        let commands = Commands()
        let terminal = AgentModelTerminal(read: { ["auto · Gemini 4 Neon · \(effort)"] }, submit: { await commands.append($0) }, send: { _ in Issue.record("No picker keystrokes are needed") })
        let target = AgentModelSelection(model: "gemini-4-neon-low", effort: effort)
        #expect(try await core.selectModel(target, models: models, terminal: terminal) == target)
        #expect(await commands.values == ["/model gemini-4-neon-\(effort)"])
    }

    @Test("Reloaded workflow variant IDs retain their native effort", arguments: [
        ("gemini-4-neon-high", "gemini-4-neon-low", "high"),
        ("gemini-4-neon-low", "gemini-4-neon-low", "low"),
        ("gemini-4-carbon-high", "gemini-4-carbon-low", "high"),
        ("gemini-4-carbon-medium", "gemini-4-carbon-low", "medium"),
    ])
    func legacyWorkflow(value: (String, String, String)) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        let node = AgentWorkflowNode(name: "Existing step", agentInstanceID: UUID(), modelSelection: .init(model: value.0, effort: nil))
        let loaded = try JSONDecoder().decode(AgentWorkflowNode.self, from: JSONEncoder().encode(node))
        let selection = try #require(loaded.modelSelection)
        #expect(selection.effort == nil)
        let commands = Commands()
        let name = value.0.contains("neon") ? "Gemini 4 Neon" : "Gemini 4 Carbon"
        let terminal = AgentModelTerminal(read: { await commands.footer(model: name) }, submit: { await commands.append($0) }, send: { _ in Issue.record("No picker keys expected") })
        #expect(try await core.selectModel(selection, models: models, terminal: terminal) == .init(model: value.1, effort: value.2))
        #expect(await commands.values == ["/model \(value.0)"])
        #expect(loaded.modelSelection == node.modelSelection)
    }

    @Test("An explicit effort overrides a legacy variant and fixed-effort models stay unchanged")
    func legacyExplicitEffort() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        let commands = Commands()
        let terminal = AgentModelTerminal(read: { ["auto · Gemini 4 Neon · xhigh"] }, submit: { await commands.append($0) }, send: { _ in })
        #expect(try await core.selectModel(.init(model: "gemini-4-neon-high", effort: "xhigh"), models: models, terminal: terminal) == .init(model: "gemini-4-neon-low", effort: "xhigh"))
        #expect(await commands.values == ["/model gemini-4-neon-xhigh"])
        let plain = AgentModelTerminal(read: { ["auto · Orchestrator (Neon)"] }, submit: { await commands.append($0) }, send: { _ in })
        let fixed = AgentModelSelection(model: "gemini-pro-orchestrator-neon", effort: nil)
        #expect(try await core.selectModel(fixed, models: models, terminal: plain) == fixed)
    }

    @Test("Unknown native variants are rejected without sending input", arguments: ["gemini-4-neon-max", "gemini-4-neon-higher", "other-high"])
    func unknownLegacyID(id: String) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        let terminal = AgentModelTerminal(read: { [] }, submit: { _ in Issue.record("Unknown ID must not submit") }, send: { _ in Issue.record("Unknown ID must not send keys") })
        await #expect(throws: AgentModelError.self) {
            try await core.selectModel(.init(model: id, effort: nil), models: models, terminal: terminal)
        }
    }

    @Test("Unsupported effort is rejected before sending input")
    func invalidEffort() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        let terminal = AgentModelTerminal(read: { [] }, submit: { _ in Issue.record("Invalid effort must not submit") }, send: { _ in Issue.record("Invalid effort must not send keys") })
        await #expect(throws: AgentModelError.self) {
            try await core.selectModel(.init(model: "gemini-4-carbon-low", effort: "xhigh"), models: models, terminal: terminal)
        }
    }

    @Test("A stale effort on the right model does not confirm the change")
    func waitsForEffort() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        let commands = Commands()
        let terminal = AgentModelTerminal(read: { await commands.confirmation() }, submit: { await commands.append($0) }, send: { _ in })
        let target = AgentModelSelection(model: "gemini-4-neon-low", effort: "xhigh")
        #expect(try await core.selectModel(target, models: models, terminal: terminal) == target)
        #expect(await commands.reads == 2)
    }

    @Test("Launch model arguments resolve grouped variants and preserve runtime flags")
    func launchModelArguments() throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        #expect(core.supportsLaunchModelSelection)
        let base = LaunchCommand(
            command: "agy",
            args: ["--no-server", "--settings", "/tmp/settings.json", "--model", "gemini-4-carbon-low", "--effort", "low"]
        )
        let grouped = try core.applyingLaunchModel(.init(model: "gemini-4-neon-low", effort: "xhigh"), to: base)
        #expect(grouped.args == ["--no-server", "--settings", "/tmp/settings.json", "--model", "gemini-4-neon-xhigh"])
        #expect(!grouped.args.contains("--effort"))

        let standalone = try core.applyingLaunchModel(.init(model: "gemini-pro-orchestrator-neon", effort: nil), to: base)
        #expect(standalone.args == ["--no-server", "--settings", "/tmp/settings.json", "--model", "gemini-pro-orchestrator-neon"])
    }

    @Test("Subprocess timeout reports timeout instead of misleading login guidance")
    func subprocessTimeoutReportsTimeoutReason() async {
        let context = AgentModelContext(
            invocation: .init(executable: "/fixture/agy", arguments: [], version: "1.6.6"),
            environment: [:],
            directory: "/tmp",
            discoveryExecutable: "/fixture/agy",
            discoveryVersion: "1.6.6"
        )
        await withDependencies {
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                ProcessResult(
                    exitCode: 1,
                    stdout: Data(),
                    stderr: Data("Fetching available models...\nError: timed out waiting for available models\n".utf8)
                )
            }
        } operation: {
            let core = AntigravityPluginCore(sidecar: EchoPluginCore())
            do {
                _ = try await core.modelOptions(context)
                Issue.record("Expected modelOptions to throw when cold agy models times out")
            } catch let error as AgentModelError {
                #expect(error.message.localizedCaseInsensitiveContains("timed out"))
                #expect(!error.message.localizedCaseInsensitiveContains("check its login"))
            } catch {
                Issue.record("Unexpected error type: \(error)")
            }
        }

        // ProcessRunnerError.timeout also maps to AgentModelError timeout.
        await withDependencies {
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                throw ProcessRunnerError.timeout
            }
        } operation: {
            let core = AntigravityPluginCore(sidecar: EchoPluginCore())
            do {
                _ = try await core.modelOptions(context)
                Issue.record("Expected modelOptions to throw on ProcessRunnerError.timeout")
            } catch let error as AgentModelError {
                #expect(error.message.localizedCaseInsensitiveContains("timed out"))
            } catch {
                Issue.record("Unexpected error type: \(error)")
            }
        }

        // Non-timeout failures preserve login guidance.
        await withDependencies {
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("Not signed in\n".utf8))
            }
        } operation: {
            let core = AntigravityPluginCore(sidecar: EchoPluginCore())
            do {
                _ = try await core.modelOptions(context)
                Issue.record("Expected modelOptions to throw on non-zero exit")
            } catch let error as AgentModelError {
                #expect(error.message.localizedCaseInsensitiveContains("check its login"))
            } catch {
                Issue.record("Unexpected error type: \(error)")
            }
        }
    }

    @Test("Live GetAvailableModels JSON preserves sorted order, excludes internal models, and parses ux dev footer")
    func parseLiveAvailableModelsJSON() throws {
        let payload = Self.liveAvailableModelsFixtureJSON()
        let models = try AntigravityPluginCore.parseLiveAvailableModels(payload)
        #expect(models.map(\.name) == ["Gemini Neon", "Gemini Carbon", "Orchestrator (Neon)", "Claude Opus 5.5"])
        #expect(models[0].id == "gemini-4-neon-low")
        #expect(models[0].efforts == ["low", "medium", "high", "xhigh"])
        #expect(models[0].defaultEffort == "high")
        #expect(models[0].contextWindowTokens == 1_048_576)
        #expect(models[2].id == "gemini-pro-orchestrator-neon")
        #expect(models[2].efforts.isEmpty)
        #expect(models[3].id == "claude-opus-5-5-low")
        #expect(models[3].efforts == ["low", "medium", "high"])
        #expect(models[3].contextWindowTokens == 1_000_000)

        // Internal/image/tab models present in `models` but omitted from `agentModelSorts` are excluded.
        #expect(!models.contains { $0.id.contains("tab_flash") || $0.id.contains("nano-banana") })

        // Matches the real ux dev footer line cleanly.
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let selection = core.modelSelection(
            lines: ["? for shortcuts                                                                  auto · Gemini Neon · xhigh"],
            models: models
        )
        #expect(selection == .init(model: "gemini-4-neon-low", effort: "xhigh"))

        // Empty sorts or malformed JSON throw.
        #expect(throws: AgentModelError.self) {
            try AntigravityPluginCore.parseLiveAvailableModels(Data(#"{"response":{"models":{},"agentModelSorts":[]}}"#.utf8))
        }
        #expect(throws: AgentModelError.self) {
            try AntigravityPluginCore.parseLiveAvailableModels(Data("not-json".utf8))
        }
    }

    @Test("Live agy session reads models from verified loopback Language Server without spawning cold agy models")
    func liveSessionUsesVerifiedLoopbackLSOverTimedOutCLI() async throws {
        let server = try LoopbackModelServerFixture(responseBody: Self.liveAvailableModelsFixtureJSON())
        defer { server.stop() }
        try server.writeDiscoveryFile()

        let cliCalls = LockIsolated(0)
        let context = AgentModelContext(
            invocation: .init(
                executable: "/fixture/agy",
                arguments: ["--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#, "--no-server"],
                configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": server.root.path],
                version: "1.6.6"
            ),
            environment: ["ANTIGRAVITY_GEMINI_DIR": server.root.path],
            directory: "/tmp",
            discoveryExecutable: "/fixture/agy",
            discoveryVersion: "1.6.6",
            liveSession: .init(
                paneID: "%87",
                processID: server.processID,
                runtimeID: server.runtimeID,
                conversationID: nil
            )
        )

        let models = try await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self] = .liveValue
            $0[AntigravityLSModelClient.self] = .liveValue
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                cliCalls.withValue { $0 += 1 }
                return ProcessResult(
                    exitCode: 1,
                    stdout: Data(),
                    stderr: Data("Error: timed out waiting for available models\n".utf8)
                )
            }
        } operation: {
            let core = AntigravityPluginCore(sidecar: EchoPluginCore())
            return try await core.modelOptions(context)
        }

        #expect(cliCalls.value == 0)
        #expect(server.requestCount == 1)
        #expect(models.map(\.name) == ["Gemini Neon", "Gemini Carbon", "Orchestrator (Neon)", "Claude Opus 5.5"])
        #expect(models[0].contextWindowTokens == 1_048_576)
    }

    @Test("Unavailable or unready live LS falls back cleanly to agy models subprocess")
    func fallsBackToSubprocessWhenLiveLSUnavailableOrEmpty() async throws {
        let endpoint = try #require(AntigravityLSEndpoint(address: "127.0.0.1:62498", csrfToken: "csrf-token"))
        let context = AgentModelContext(
            invocation: .init(executable: "/fixture/agy", arguments: [], version: "1.6.6"),
            environment: [:],
            directory: "/tmp",
            discoveryExecutable: "/fixture/agy",
            discoveryVersion: "1.6.6",
            liveSession: .init(paneID: "%87", processID: "75890", runtimeID: "rt-75890", conversationID: nil)
        )

        // 1. Live LS returns empty catalog while booting -> falls back to CLI subprocess.
        let cliCalls = LockIsolated(0)
        let models = try await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self].discoverProcess = { _, _, _ in .found(endpoint) }
            $0[AntigravityLSEndpointDiscoveryClient.self].isProcessAlive = { _, _ in true }
            $0[AntigravityLSModelClient.self].availableModels = { _, _ in
                Data(#"{"response":{"models":{},"agentModelSorts":[]}}"#.utf8)
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                cliCalls.withValue { $0 += 1 }
                return ProcessResult(exitCode: 0, stdout: Data("gemini-4-neon-high\tGemini Neon (High)\n".utf8), stderr: Data())
            }
        } operation: {
            try await AntigravityPluginCore(sidecar: EchoPluginCore()).modelOptions(context)
        }
        #expect(cliCalls.value == 1)
        #expect(models.map(\.name) == ["Gemini Neon"])

        // 2. Cold/pre-launch context without liveSession uses CLI subprocess directly.
        let coldContext = AgentModelContext(
            invocation: .init(executable: "/fixture/agy", arguments: [], version: "1.6.6"),
            environment: [:],
            directory: "/tmp",
            discoveryExecutable: "/fixture/agy",
            discoveryVersion: "1.6.6"
        )
        let coldModels = try await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self].discoverProcess = { _, _, _ in
                Issue.record("Cold context without liveSession must not probe daemon discovery")
                return .unavailable(reason: "none")
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                ProcessResult(exitCode: 0, stdout: Data("gemini-4-carbon-low\tGemini Carbon (Low)\n".utf8), stderr: Data())
            }
        } operation: {
            try await AntigravityPluginCore(sidecar: EchoPluginCore()).modelOptions(coldContext)
        }
        #expect(coldModels.map(\.name) == ["Gemini Carbon"])
    }

    @Test("Live LS fails closed on process mismatch or mid-RPC process exit without spawning subprocess")
    func liveLSFailsClosedWhenProcessChanges() async throws {
        let endpoint = try #require(AntigravityLSEndpoint(address: "127.0.0.1:62498", csrfToken: "csrf-token"))
        let context = AgentModelContext(
            invocation: .init(executable: "/fixture/agy", arguments: [], version: "1.6.6"),
            environment: [:],
            directory: "/tmp",
            discoveryExecutable: "/fixture/agy",
            discoveryVersion: "1.6.6",
            liveSession: .init(paneID: "%87", processID: "75890", runtimeID: "rt-75890", conversationID: nil)
        )

        // 1. Discovery reports process mismatch -> fail closed, 0 CLI calls.
        let cliCalls = LockIsolated(0)
        await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self].discoverProcess = { _, _, _ in
                .processMismatch(reason: "The Agent process changed.")
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                cliCalls.withValue { $0 += 1 }
                return ProcessResult(exitCode: 0, stdout: Data("gemini-4-neon-high\tGemini Neon (High)\n".utf8), stderr: Data())
            }
        } operation: {
            await #expect(throws: AgentModelError.self) {
                _ = try await AntigravityPluginCore(sidecar: EchoPluginCore()).modelOptions(context)
            }
        }
        #expect(cliCalls.value == 0)

        // 2. Process exits during the loopback HTTP RPC -> fail closed, 0 CLI calls.
        let aliveChecks = LockIsolated(0)
        await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self].discoverProcess = { _, _, _ in .found(endpoint) }
            $0[AntigravityLSEndpointDiscoveryClient.self].isProcessAlive = { _, _ in
                aliveChecks.withValue { count -> Bool in
                    count += 1
                    return count == 1 // alive before RPC, dead after RPC
                }
            }
            $0[AntigravityLSModelClient.self].availableModels = { _, _ in
                Self.liveAvailableModelsFixtureJSON()
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                cliCalls.withValue { $0 += 1 }
                return ProcessResult(exitCode: 0, stdout: Data("gemini-4-neon-high\tGemini Neon (High)\n".utf8), stderr: Data())
            }
        } operation: {
            await #expect(throws: AgentModelError.self) {
                _ = try await AntigravityPluginCore(sidecar: EchoPluginCore()).modelOptions(context)
            }
        }
        #expect(cliCalls.value == 0)
    }

    @Test("Process daemon discovery verifies kernel listen socket, permissions, and runtimeID")
    func discoverForProcessSecurityChecks() throws {
        let server = try LoopbackModelServerFixture(responseBody: Data())
        defer { server.stop() }
        try server.writeDiscoveryFile()

        // Valid owner-only discovery file + active loopback listen socket succeeds without presence lock.
        let found = AntigravityDaemonDiscovery.discoverForProcess(
            processID: server.processID,
            runtimeID: server.runtimeID,
            configurationRoot: server.root.path
        )
        #expect(found == .found(try #require(AntigravityLSEndpoint(address: "127.0.0.1:\(server.port)", csrfToken: server.csrfToken))))

        // Wrong runtimeID fails closed with processMismatch.
        let wrongRuntime = AntigravityDaemonDiscovery.discoverForProcess(
            processID: server.processID,
            runtimeID: "0:0:0:0",
            configurationRoot: server.root.path
        )
        if case .processMismatch = wrongRuntime {} else {
            Issue.record("Expected processMismatch for mismatched runtimeID, got \(wrongRuntime)")
        }

        // World-readable discovery file is rejected.
        let file = server.daemonDir.appendingPathComponent("cli_\(server.port).json")
        try #require(chmod(file.path, 0o644) == 0)
        let loosePerms = AntigravityDaemonDiscovery.discoverForProcess(
            processID: server.processID,
            runtimeID: server.runtimeID,
            configurationRoot: server.root.path
        )
        if case .unavailable = loosePerms {} else {
            Issue.record("Expected unavailable for world-readable discovery file, got \(loosePerms)")
        }
        try #require(chmod(file.path, 0o600) == 0)

        // Closing the listening socket makes discovery reject the stale file.
        server.closeSocketOnly()
        let closedSocket = AntigravityDaemonDiscovery.discoverForProcess(
            processID: server.processID,
            runtimeID: server.runtimeID,
            configurationRoot: server.root.path
        )
        if case .unavailable = closedSocket {} else {
            Issue.record("Expected unavailable when target process is no longer listening on port, got \(closedSocket)")
        }
    }

    @Test("R02/R03: Effective --settings follows last-wins semantics, replays inline overrides on CLI fallback, and fails closed on unreplayable settings")
    func effectiveSettingsLastWinsAndCLIFallbackReplay() async throws {
        // 1. Last-wins parsing semantics (R02).
        #expect(AntigravityPluginCore.effectiveModelSettings(from: [
            "--settings", #"{"modelProvider":"gemini"}"#,
            "--settings", #"{"agentViewOnStart":false}"#,
        ]) == .none)

        let overriddenToOfficial = AntigravityPluginCore.effectiveModelSettings(from: [
            "--settings", #"{"modelProvider":"gemini"}"#,
            "--settings", #"{"modelProvider":""}"#,
        ])
        #expect(overriddenToOfficial == .inline(
            modelProvider: "",
            canonicalCustomModelsJSON: nil,
            replayJSON: #"{"modelProvider":""}"#
        ))

        let customConfig = #"{"customModels":{"my-model":{"modelName":"gemini-2.5-pro","label":"My Model"}}}"#
        let overriddenToCustom = AntigravityPluginCore.effectiveModelSettings(from: [
            "--settings", #"{"agentViewOnStart":false}"#,
            "--settings={\"modelProvider\":\"gemini\",\"customModelsConfig\":\(customConfig)}",
        ])
        if case let .inline(provider, canonicalCustom, replayJSON) = overriddenToCustom {
            #expect(provider == "gemini")
            #expect(canonicalCustom != nil)
            #expect(replayJSON.contains(#""modelProvider":"gemini""#))
            #expect(replayJSON.contains(#""customModelsConfig""#))
        } else {
            Issue.record("Expected .inline for valid customModelsConfig, got \(overriddenToCustom)")
        }

        if case .unreplayable = AntigravityPluginCore.effectiveModelSettings(from: ["--settings", "/tmp/external.json"]) {} else {
            Issue.record("Expected .unreplayable for file path --settings")
        }
        if case .unreplayable = AntigravityPluginCore.effectiveModelSettings(from: ["--settings", #"{"modelProvider":123}"#]) {} else {
            Issue.record("Expected .unreplayable for non-string modelProvider")
        }
        if case .unreplayable = AntigravityPluginCore.effectiveModelSettings(from: ["--settings", #"{"modelProvider":"gemini"}"#, "--settings"]) {} else {
            Issue.record("Expected .unreplayable for trailing dangling --settings")
        }
        if case .unreplayable = AntigravityPluginCore.effectiveModelSettings(from: ["--settings", #"{"apiEndpoint":"https://proxy.example"}"#]) {} else {
            Issue.record("Expected .unreplayable for unknown top-level inline --settings key")
        }
        if case .unreplayable = AntigravityPluginCore.effectiveModelSettings(from: ["--settings", #"{"modelProvider":"gemini","unknownFlag":true}"#]) {} else {
            Issue.record("Expected .unreplayable when inline --settings mixes unknown top-level keys")
        }

        // 2. R03: Live LS returns empty catalog on an untagged session whose `--settings`
        //    explicitly overrides on-disk Gemini API config to Google official (`modelProvider:""`).
        //    CLI fallback MUST replay `--settings {"modelProvider":""}` instead of running bare `agy models`.
        let endpoint = try #require(AntigravityLSEndpoint(address: "127.0.0.1:62498", csrfToken: "csrf"))
        let recordedArgs = LockIsolated<[[String]]>([])
        let officialCtx = AgentModelContext(
            invocation: .init(
                executable: "/fixture/agy",
                arguments: ["--settings", #"{"modelProvider":"gemini"}"#, "--settings", #"{"modelProvider":"","agentViewOnStart":false}"#],
                providerID: nil,
                version: "1.6.6"
            ),
            environment: [:],
            directory: "/tmp",
            discoveryExecutable: "/fixture/agy",
            discoveryVersion: "1.6.6",
            liveSession: .init(paneID: "%87", processID: "75890", runtimeID: "rt-75890", conversationID: nil)
        )
        let replayedModels = try await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self].discoverProcess = { _, _, _ in .found(endpoint) }
            $0[AntigravityLSEndpointDiscoveryClient.self].isProcessAlive = { _, _ in true }
            $0[AntigravityLSModelClient.self].availableModels = { _, _ in
                Data(#"{"response":{"models":{},"agentModelSorts":[]}}"#.utf8)
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, args, _, _, _, _ in
                recordedArgs.withValue { $0.append(args) }
                return ProcessResult(exitCode: 0, stdout: Data("gemini-4-neon-high\tGemini Neon (High)\n".utf8), stderr: Data())
            }
        } operation: {
            try await AntigravityPluginCore(sidecar: EchoPluginCore()).modelOptions(officialCtx)
        }
        #expect(replayedModels.map(\.name) == ["Gemini Neon"])
        #expect(recordedArgs.value == [["--settings", #"{"modelProvider":""}"#, "models"]])

        // 3. R03: Unreplayable `--settings /tmp/custom.json` when LS is empty MUST fail closed
        //    with zero CLI fallback executions instead of running bare `agy models`.
        let unreplayableCLI = LockIsolated(0)
        let fileSettingsCtx = AgentModelContext(
            invocation: .init(
                executable: "/fixture/agy",
                arguments: ["--settings", "/tmp/custom-agy.json"],
                providerID: nil,
                version: "1.6.6"
            ),
            environment: [:],
            directory: "/tmp",
            discoveryExecutable: "/fixture/agy",
            discoveryVersion: "1.6.6",
            liveSession: .init(paneID: "%87", processID: "75890", runtimeID: "rt-75890", conversationID: nil)
        )
        await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self].discoverProcess = { _, _, _ in .found(endpoint) }
            $0[AntigravityLSEndpointDiscoveryClient.self].isProcessAlive = { _, _ in true }
            $0[AntigravityLSModelClient.self].availableModels = { _, _ in
                Data(#"{"response":{"models":{},"agentModelSorts":[]}}"#.utf8)
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                unreplayableCLI.withValue { $0 += 1 }
                return ProcessResult(exitCode: 0, stdout: Data("gemini-4-neon-high\tGemini Neon (High)\n".utf8), stderr: Data())
            }
        } operation: {
            await #expect(throws: AgentModelError.self) {
                _ = try await AntigravityPluginCore(sidecar: EchoPluginCore()).modelOptions(fileSettingsCtx)
            }
        }
        #expect(unreplayableCLI.value == 0)

        // 4. R03: Tagged custom API provider live session launched with `model-a` whose Settings
        //    were later mutated to `model-b` MUST replay launch `model-a` on CLI fallback (and a
        //    live session launched without customModelsConfig must not inherit newly added `model-b`),
        //    while pre-launch (`liveSession == nil`) queries continue using the latest Settings `model-b`.
        let mutatedProviderSettings = AntigravitySettings(
            providers: [
                AntigravityProviderProfile(
                    id: "custom-api",
                    name: "Custom API",
                    baseURL: "https://api.example.com",
                    models: ["model-b"],
                    environmentKey: "GEMINI_API_KEY",
                    customModelsEnabled: true
                ),
            ]
        )
        let customCore = AntigravityPluginCore(sidecar: EchoPluginCore())
        _ = await customCore.applySettings(try JSONEncoder().encode(mutatedProviderSettings))

        let liveLaunchWithModelA = #"{"agentViewOnStart":false,"customModelsConfig":{"customModels":{"model-a":{"modelName":"model-a"}}},"modelProvider":"gemini"}"#
        let liveCustomAArgs = LockIsolated<[[String]]>([])
        let liveCustomACtx = AgentModelContext(
            invocation: .init(
                executable: "/fixture/agy",
                arguments: ["--settings", liveLaunchWithModelA],
                providerID: "custom-api",
                version: "1.6.6"
            ),
            environment: ["GEMINI_API_KEY": "sk-test"],
            directory: "/tmp",
            discoveryExecutable: "/fixture/agy",
            discoveryVersion: "1.6.6",
            liveSession: .init(paneID: "%87", processID: "75890", runtimeID: "rt-75890", conversationID: nil)
        )
        let liveCustomNoCustomModelsCtx = AgentModelContext(
            invocation: .init(
                executable: "/fixture/agy",
                arguments: ["--settings", #"{"agentViewOnStart":false,"modelProvider":"gemini"}"#],
                providerID: "custom-api",
                version: "1.6.6"
            ),
            environment: ["GEMINI_API_KEY": "sk-test"],
            directory: "/tmp",
            discoveryExecutable: "/fixture/agy",
            discoveryVersion: "1.6.6",
            liveSession: .init(paneID: "%88", processID: "75891", runtimeID: "rt-75891", conversationID: nil)
        )
        let preLaunchCustomCtx = AgentModelContext(
            invocation: .init(
                executable: "/fixture/agy",
                arguments: [],
                providerID: "custom-api",
                version: "1.6.6"
            ),
            environment: ["GEMINI_API_KEY": "sk-test"],
            directory: "/tmp",
            discoveryExecutable: "/fixture/agy",
            discoveryVersion: "1.6.6",
            liveSession: nil
        )
        let liveCustomUnreplayableCtx = AgentModelContext(
            invocation: .init(
                executable: "/fixture/agy",
                arguments: ["--settings", "/tmp/custom-override.json"],
                providerID: "custom-api",
                version: "1.6.6"
            ),
            environment: ["GEMINI_API_KEY": "sk-test"],
            directory: "/tmp",
            discoveryExecutable: "/fixture/agy",
            discoveryVersion: "1.6.6",
            liveSession: .init(paneID: "%89", processID: "75892", runtimeID: "rt-75892", conversationID: nil)
        )
        try await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self].discoverProcess = { _, _, _ in .found(endpoint) }
            $0[AntigravityLSEndpointDiscoveryClient.self].isProcessAlive = { _, _ in true }
            $0[AntigravityLSModelClient.self].availableModels = { _, _ in
                Data(#"{"response":{"models":{},"agentModelSorts":[]}}"#.utf8)
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, args, _, _, _, _ in
                liveCustomAArgs.withValue { $0.append(args) }
                return ProcessResult(exitCode: 0, stdout: Data("model-a\tModel A\n".utf8), stderr: Data())
            }
        } operation: {
            _ = try await customCore.modelOptions(liveCustomACtx)
            _ = try await customCore.modelOptions(liveCustomNoCustomModelsCtx)
            _ = try await customCore.modelOptions(preLaunchCustomCtx)
            await #expect(throws: AgentModelError.self) {
                _ = try await customCore.modelOptions(liveCustomUnreplayableCtx)
            }
        }
        #expect(liveCustomAArgs.value.count == 3)
        #expect(liveCustomAArgs.value[0].count == 3)
        #expect(liveCustomAArgs.value[0][0] == "--settings")
        #expect(liveCustomAArgs.value[0][1].contains("model-a"))
        #expect(!liveCustomAArgs.value[0][1].contains("model-b"))
        #expect(liveCustomAArgs.value[0][2] == "models")
        #expect(liveCustomAArgs.value[1] == ["--settings", #"{"modelProvider":"gemini"}"#, "models"])
        #expect(liveCustomAArgs.value[2][0] == "--settings")
        #expect(liveCustomAArgs.value[2][1].contains("model-b"))
        #expect(liveCustomAArgs.value[2][2] == "models")
    }

    @Test("R04: Bounded live LS HTTP client aborts oversized chunked and Content-Length responses before buffering past 4 MiB")
    func boundedLSClientAbortsOversizedResponsesEarly() async throws {
        // 1. Chunked response without Content-Length streaming > 4 MiB (128 x 64 KiB = 8 MiB)
        //    must abort early with `.responseTooLarge` rather than reading all 8 MiB.
        let chunkedServer = try OversizedChunkedServerFixture(chunkBytes: 64 * 1_024, chunkCount: 128, includeContentLength: false)
        defer { chunkedServer.stop() }
        let chunkedEndpoint = try #require(AntigravityLSEndpoint(address: "127.0.0.1:\(chunkedServer.port)", csrfToken: chunkedServer.csrfToken))
        do {
            _ = try await AntigravityLSModelClient.liveValue.availableModels(chunkedEndpoint, 5)
            Issue.record("Expected oversized chunked response to throw responseTooLarge")
        } catch let error as AntigravityLSModelError {
            #expect(error == .responseTooLarge)
        }
        // Server should observe broken pipe / early close before sending all 128 chunks (8 MiB).
        #expect(chunkedServer.chunksWritten < 128)

        // 2. Oversized Content-Length (> 4 MiB) is rejected on response headers with zero body chunks required.
        let headerServer = try OversizedChunkedServerFixture(chunkBytes: 64 * 1_024, chunkCount: 128, includeContentLength: true)
        defer { headerServer.stop() }
        let headerEndpoint = try #require(AntigravityLSEndpoint(address: "127.0.0.1:\(headerServer.port)", csrfToken: headerServer.csrfToken))
        do {
            _ = try await AntigravityLSModelClient.liveValue.availableModels(headerEndpoint, 5)
            Issue.record("Expected oversized Content-Length response to throw responseTooLarge")
        } catch let error as AntigravityLSModelError {
            #expect(error == .responseTooLarge)
        }
    }

    private final class OversizedChunkedServerFixture: @unchecked Sendable {
        let port: UInt16
        let csrfToken = "csrf-\(UUID().uuidString)"
        private var listenFD: Int32
        private let lock = NSLock()
        private var _chunksWritten = 0
        private var thread: Thread?

        var chunksWritten: Int {
            lock.withLock { _chunksWritten }
        }

        init(chunkBytes: Int, chunkCount: Int, includeContentLength: Bool) throws {
            let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            try #require(sock >= 0)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, Darwin.listen(sock, 4) == 0 else {
                Darwin.close(sock)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            var actual = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let gotName = withUnsafeMutablePointer(to: &actual) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(sock, $0, &length)
                }
            }
            guard gotName == 0 else {
                Darwin.close(sock)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            self.listenFD = sock
            self.port = UInt16(bigEndian: actual.sin_port)

            let serverFD = sock
            let t = Thread { [weak self] in
                let clientFD = Darwin.accept(serverFD, nil, nil)
                guard clientFD >= 0 else { return }
                defer { Darwin.close(clientFD) }
                var noSigPipe: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                var buf = [UInt8](repeating: 0, count: 4_096)
                _ = Darwin.read(clientFD, &buf, buf.count)

                let totalBytes = chunkBytes * chunkCount
                let header: String = if includeContentLength {
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(totalBytes)\r\nConnection: close\r\n\r\n"
                } else {
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                }
                let headerBytes = Data(header.utf8)
                let headerSent = headerBytes.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.write(clientFD, base, headerBytes.count)
                }
                guard headerSent == headerBytes.count else { return }

                let chunkPayload = Data(repeating: UInt8(ascii: "a"), count: chunkBytes)
                let framedChunk: Data = if includeContentLength {
                    chunkPayload
                } else {
                    Data("\(String(chunkBytes, radix: 16))\r\n".utf8) + chunkPayload + Data("\r\n".utf8)
                }
                for index in 0..<chunkCount {
                    let ok = framedChunk.withUnsafeBytes { raw -> Bool in
                        guard let base = raw.baseAddress else { return false }
                        var offset = 0
                        while offset < framedChunk.count {
                            let written = Darwin.write(clientFD, base.advanced(by: offset), framedChunk.count - offset)
                            if written <= 0 { return false }
                            offset += written
                        }
                        return true
                    }
                    if !ok { return }
                    self?.lock.withLock { self?._chunksWritten = index + 1 }
                    // Yield briefly after the 4 MiB threshold so the client cancel closes the socket deterministically.
                    if (index + 1) * chunkBytes > AntigravityLSModelClient.maxResponseBytes {
                        usleep(10_000)
                    }
                }
                if !includeContentLength {
                    let terminator = Data("0\r\n\r\n".utf8)
                    _ = terminator.withUnsafeBytes { raw in
                        raw.baseAddress.map { Darwin.write(clientFD, $0, terminator.count) }
                    }
                }
            }
            t.start()
            self.thread = t
        }

        func stop() {
            let fd = lock.withLock { () -> Int32 in
                let old = listenFD
                listenFD = -1
                return old
            }
            if fd >= 0 {
                Darwin.shutdown(fd, SHUT_RDWR)
                Darwin.close(fd)
            }
        }
    }

    private static func liveAvailableModelsFixtureJSON() -> Data {
        Data(#"""
        {
          "response": {
            "models": {
              "gemini-4-neon-high": {"displayName": "Gemini Neon (High)", "maxTokens": 1048576},
              "gemini-4-neon-xhigh": {"displayName": "Gemini Neon (XHigh)", "maxTokens": 1048576},
              "gemini-4-neon-medium": {"displayName": "Gemini Neon (Medium)", "maxTokens": 1048576},
              "gemini-4-neon-low": {"displayName": "Gemini Neon (Low)", "maxTokens": 1048576},
              "gemini-4-carbon-medium": {"displayName": "Gemini Carbon (Medium)", "maxTokens": 1048576},
              "gemini-4-carbon-high": {"displayName": "Gemini Carbon (High)", "maxTokens": 1048576},
              "gemini-4-carbon-low": {"displayName": "Gemini Carbon (Low)", "maxTokens": 1048576},
              "gemini-pro-orchestrator-neon": {"displayName": "Orchestrator (Neon)", "maxTokens": 1048576},
              "claude-opus-5-5-low": {"displayName": "Claude Opus 5.5 (Low)", "maxTokens": 1000000},
              "claude-opus-5-5-medium": {"displayName": "Claude Opus 5.5 (Medium)", "maxTokens": 1000000},
              "claude-opus-5-5-high": {"displayName": "Claude Opus 5.5 (High)", "maxTokens": 1000000},
              "tab_flash_lite_preview": {"displayName": "Internal Tab Preview", "maxTokens": 32768},
              "gemini-nano-banana-3": {"displayName": "Nano Banana 3", "maxTokens": 65536}
            },
            "agentModelSorts": [
              {
                "displayName": "Recommended",
                "groups": [
                  {
                    "modelIds": [
                      "gemini-4-neon-high",
                      "gemini-4-neon-xhigh",
                      "gemini-4-neon-medium",
                      "gemini-4-neon-low",
                      "gemini-4-carbon-medium",
                      "gemini-4-carbon-high",
                      "gemini-4-carbon-low",
                      "gemini-pro-orchestrator-neon",
                      "claude-opus-5-5-low",
                      "claude-opus-5-5-medium",
                      "claude-opus-5-5-high"
                    ]
                  }
                ]
              }
            ]
          }
        }
        """#.utf8)
    }

    private final class LoopbackModelServerFixture: @unchecked Sendable {
        let root: URL
        let daemonDir: URL
        let pid = getpid()
        let processID: String
        let runtimeID: String
        let port: UInt16
        let csrfToken = "csrf-\(UUID().uuidString)"
        private var listenFD: Int32
        private let responseBody: Data
        private let lock = NSLock()
        private var _requestCount = 0
        private var thread: Thread?

        var requestCount: Int {
            lock.withLock { _requestCount }
        }

        init(responseBody: Data) throws {
            self.responseBody = responseBody
            self.root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-agy-live-models-\(UUID())")
                .resolvingSymlinksInPath()
            self.daemonDir = root.appendingPathComponent("antigravity-cli/daemon")
            self.processID = String(pid)
            self.runtimeID = try #require(AntigravityDaemonDiscovery.processRuntimeID(pid: pid))
            try FileManager.default.createDirectory(at: daemonDir, withIntermediateDirectories: true)
            try #require(chmod(daemonDir.path, 0o700) == 0)

            let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            try #require(sock >= 0)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, Darwin.listen(sock, 4) == 0 else {
                Darwin.close(sock)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            var actual = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let gotName = withUnsafeMutablePointer(to: &actual) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(sock, $0, &length)
                }
            }
            guard gotName == 0 else {
                Darwin.close(sock)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            self.listenFD = sock
            self.port = UInt16(bigEndian: actual.sin_port)

            if !responseBody.isEmpty {
                let serverFD = sock
                let expectedToken = csrfToken
                let body = responseBody
                let t = Thread { [weak self] in
                    while true {
                        let clientFD = Darwin.accept(serverFD, nil, nil)
                        if clientFD < 0 { break }
                        defer { Darwin.close(clientFD) }
                        var requestData = Data()
                        var buf = [UInt8](repeating: 0, count: 4_096)
                        while true {
                            let n = Darwin.read(clientFD, &buf, buf.count)
                            if n <= 0 { break }
                            requestData.append(buf, count: n)
                            if let text = String(data: requestData, encoding: .utf8),
                               text.contains("\r\n\r\n") {
                                break
                            }
                        }
                        let rawRequest = String(data: requestData, encoding: .utf8) ?? ""
                        let validPath = rawRequest.contains("POST /exa.language_server_pb.LanguageServerService/GetAvailableModels HTTP/")
                        let validCSRF = rawRequest.lowercased().contains("x-antigravity-csrf-token: \(expectedToken.lowercased())")
                        let validConnect = rawRequest.lowercased().contains("connect-protocol-version: 1")
                        self?.lock.withLock { self?._requestCount += 1 }
                        let replyBody = (validPath && validCSRF && validConnect) ? body : Data("{}".utf8)
                        let status = (validPath && validCSRF && validConnect) ? "200 OK" : "403 Forbidden"
                        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(replyBody.count)\r\nConnection: close\r\n\r\n"
                        var reply = Data(header.utf8)
                        reply.append(replyBody)
                        reply.withUnsafeBytes { raw in
                            if let base = raw.baseAddress {
                                _ = Darwin.write(clientFD, base, reply.count)
                            }
                        }
                    }
                }
                t.start()
                self.thread = t
            }
        }

        func writeDiscoveryFile() throws {
            let file = daemonDir.appendingPathComponent("cli_\(port).json")
            let payload: [String: Any] = [
                "pid": Int(pid),
                "httpPort": Int(port),
                "csrfToken": csrfToken,
                "subclientType": "cli",
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            try data.write(to: file, options: .atomic)
            try #require(chmod(file.path, 0o600) == 0)
        }

        func closeSocketOnly() {
            let fd = lock.withLock { () -> Int32 in
                let old = listenFD
                listenFD = -1
                return old
            }
            if fd >= 0 {
                Darwin.shutdown(fd, SHUT_RDWR)
                Darwin.close(fd)
            }
        }

        func stop() {
            closeSocketOnly()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private actor Commands {
        var values: [String] = []
        var reads = 0
        func append(_ value: String) {
            values.append(value)
        }

        func confirmation() -> [String] {
            reads += 1
            return ["auto · Gemini 4 Neon · " + (reads == 1 ? "high" : "xhigh")]
        }

        func footer(model: String) -> [String] {
            let effort = values.last?.split(separator: "-").last.map(String.init) ?? "unknown"
            return ["auto · \(model) · \(effort)"]
        }
    }
}

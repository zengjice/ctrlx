import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import ClaudeCodePluginCore

struct ClaudeForkDefaultModelTests {
    static func response(
        model: String?,
        shellModel: String = "",
        environmentModel: String? = nil,
        appliedModel: String? = "claude-sonnet-5-5",
        resolvedCommand: String? = nil,
        resolvedPath: String? = nil
    ) throws -> Data {
        var effective: [String: Any] = [:]
        effective["model"] = model
        if let environmentModel {
            effective["env"] = ["ANTHROPIC_MODEL": environmentModel]
        }
        var applied: [String: Any] = ["effort": "high"]
        applied["model"] = appliedModel
        let message: [String: Any] = [
            "type": "control_response",
            "response": ["subtype": "success", "request_id": "ctrlx-fork-defaults", "response": [
                "effective": effective, "applied": applied,
            ]],
        ]
        var prefix = Data()
        if let resolvedCommand {
            prefix.append(ClaudeForkDefaultModel.commandMarker)
            prefix.append(Data((resolvedCommand + "\0").utf8))
        }
        if let resolvedPath {
            prefix.append(ClaudeForkDefaultModel.pathMarker)
            prefix.append(Data((resolvedPath + "\0").utf8))
        }
        return try prefix + ClaudeForkDefaultModel.environmentMarker + Data((shellModel + "\0").utf8) + (JSONSerialization.data(withJSONObject: message))
    }

    @Test("Fork reads the target CLI model without a prompt or conversation", arguments: [false, true])
    func defaultModel(official: Bool) async throws {
        let id = UUID().uuidString
        let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").resolvingSymlinksInPath().path
        let root = official ? defaultRoot : "/source/claude"
        try await withDependencies {
            $0[AgentForkHistoryClient.self].root = { _, _, _ in root }
            $0[ProcessRunner.self].runWithExactEnvironment = { executable, arguments, _, timeout, limit, input in
                #expect(executable == "/usr/bin/script")
                #expect(Array(arguments.prefix(6)) == ["-q", "/dev/null", "/usr/bin/env", "-C", "/target repo", "/bin/zsh"])
                #expect(arguments[6] == "-ilc")
                let script = try #require(arguments.last)
                #expect(script.contains("claude '-p'"))
                #expect(script.contains("--no-session-persistence"))
                #expect(script.contains("{\"disableAllHooks\":true}"))
                #expect(script.contains("--strict-mcp-config") && script.contains("{\"mcpServers\":{}}"))
                #expect(!script.contains("--resume") && !script.contains(id))
                if official {
                    #expect(script.contains("unset 'CLAUDE_CONFIG_DIR'"))
                    #expect(script.contains("unset 'ANTHROPIC_MODEL'") && script.contains("unset 'ANTHROPIC_API_KEY'"))
                } else {
                    #expect(script.contains("export CLAUDE_CONFIG_DIR='/source/claude'"))
                }
                #expect(script.contains("unset CLAUDECODE"))
                #expect(timeout == 15 && limit == 2 * 1_024 * 1_024)
                let requests = try #require(input).split(separator: 10).map { try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
                #expect(requests.count == 2)
                #expect(requests.allSatisfy { $0?["type"] as? String == "control_request" })
                return try ProcessResult(exitCode: 0, stdout: Self.response(model: "target-model"), stderr: Data())
            }
        } operation: {
            let launch = try await ClaudeCodePluginCore().commandForFork(
                sessionID: id, projectPath: "/target repo", targetProviderID: official ? ClaudeCodeSettings.builtInProviderID : nil
            )
            #expect(launch.command.args == ["--resume", id, "--fork-session"])
            #expect(launch.command.env["ANTHROPIC_MODEL"] == "target-model")
            if official {
                #expect(launch.command.env["CLAUDE_CONFIG_DIR"] == nil)
                #expect(launch.unsetEnvironment.contains("CLAUDE_CONFIG_DIR"))
            } else {
                #expect(launch.command.env["CLAUDE_CONFIG_DIR"] == root)
            }
        }
    }

    @Test("Only the matching successful settings response supplies a model", arguments: [
        "{}", "{\"type\":\"system\",\"model\":\"old-model\"}",
        "{\"type\":\"control_response\",\"response\":{\"request_id\":\"other\",\"subtype\":\"success\",\"response\":{\"applied\":{\"model\":\"old-model\"}}}}",
        "{\"type\":\"control_response\",\"response\":{\"request_id\":\"ctrlx-fork-defaults\",\"subtype\":\"error\",\"error\":\"unsupported\"}}",
    ])
    func invalidResponse(value: String) {
        #expect(throws: AgentForkError.self) { try ClaudeForkDefaultModel.parse(ClaudeForkDefaultModel.environmentMarker + Data(("\0" + value).utf8)) }
    }

    @Test("Fork leaves the shell wrapper's explicit model as the only model argument", arguments: ["haiku", "opusplan"])
    func wrapperModel(model: String) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("ctrlx-fork-wrapper-\(UUID().uuidString)")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try """
        HISTFILE=/dev/null
        SAVEHIST=0
        claude() { printf '%s\\n' "$ANTHROPIC_MODEL" --model \(model) "$@"; }
        """.write(to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let id = UUID().uuidString
        let launch = try await withDependencies {
            $0[AgentForkHistoryClient.self].root = { _, _, _ in root.path }
            // get_settings reports the settings file model even when a wrapper
            // supplies --model. It must remain a lower-priority default.
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                try ProcessResult(exitCode: 0, stdout: Self.response(model: "sonnet"), stderr: Data())
            }
        } operation: {
            try await ClaudeCodePluginCore().commandForFork(sessionID: id, projectPath: root.path)
        }
        let defaultModel = try #require(launch.command.env["ANTHROPIC_MODEL"])
        let result = try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            try await ProcessRunner.liveValue.runWithExactEnvironment(
                "/usr/bin/script", ["-q", "/dev/null", "/usr/bin/env", "-C", root.path, "/bin/zsh", "-ilc", "export ANTHROPIC_MODEL=\"$1\"; shift; claude \"$@\"", "fork", defaultModel] + launch.command.args,
                ["HOME": root.path, "ZDOTDIR": root.path, "PATH": "/usr/bin:/bin"], 15, 100_000, nil
            )
        }
        #expect(result.isSuccess)
        let output = result.stdoutString
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\u{8}", with: "")
            .replacingOccurrences(of: "^D", with: "")
        #expect(output.split(separator: "\n").map(String.init) == ["sonnet", "--model", model, "--resume", id, "--fork-session"])
    }

    @Test("Fork retains model selectors and CLI environment precedence", arguments: ["opusplan", "opusplan[1m]", "haiku"])
    func selector(model: String) throws {
        #expect(try ClaudeForkDefaultModel.parse(Self.response(model: model)) == model)
        #expect(try ClaudeForkDefaultModel.parse(Self.response(model: "sonnet", shellModel: model)) == model)
        #expect(try ClaudeForkDefaultModel.parse(Self.response(model: "sonnet", shellModel: "haiku", environmentModel: model)) == model)
        #expect(try ClaudeForkDefaultModel.parse(Self.response(model: model, shellModel: "haiku", environmentModel: "")) == model)
    }

    @Test("Unconfigured Fork uses the CLI's actual default model", arguments: ["claude-opus-5-5", "claude-sonnet-5-5"], [false, true])
    func unconfiguredModel(model: String, official: Bool) async throws {
        let response = try Self.response(model: nil, appliedModel: model)
        #expect(try ClaudeForkDefaultModel.parse(response) == model)
        let id = UUID().uuidString
        let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").resolvingSymlinksInPath().path
        let root = official ? defaultRoot : "/source/claude"
        let launch = try await withDependencies {
            $0[AgentForkHistoryClient.self].root = { _, _, _ in root }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                ProcessResult(exitCode: 0, stdout: response, stderr: Data())
            }
        } operation: {
            try await ClaudeCodePluginCore().commandForFork(
                sessionID: id, projectPath: "/target repo", targetProviderID: official ? ClaudeCodeSettings.builtInProviderID : nil
            )
        }
        #expect(launch.command.env["ANTHROPIC_MODEL"] == model)
        #expect(launch.command.args == ["--resume", id, "--fork-session"])
    }

    @Test("Missing or invalid native defaults fail before Fork launch", arguments: [nil, "", "  ", "default"] as [String?])
    func missingDefault(model: String?) async throws {
        let response = try Self.response(model: nil, appliedModel: model)
        #expect(throws: AgentForkError.self) { try ClaudeForkDefaultModel.parse(response) }
        await withDependencies {
            $0[AgentForkHistoryClient.self].root = { _, _, _ in "/source/claude" }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                ProcessResult(exitCode: 0, stdout: response, stderr: Data())
            }
        } operation: {
            await #expect(throws: AgentForkError.self) {
                try await ClaudeCodePluginCore().commandForFork(sessionID: UUID().uuidString, projectPath: "/target repo")
            }
        }
    }

    @Test("The probe loads zsh startup variables in the destination before Provider overrides", arguments: [false, true])
    func loginShell(official: Bool) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("ctrlx-fork-shell-\(UUID().uuidString)")
        let project = root.appendingPathComponent("target repo")
        try files.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try """
        HISTFILE=/dev/null
        SAVEHIST=0
        printf 'startup noise without a newline'
        export ANTHROPIC_MODEL=haiku
        export CLAUDE_CONFIG_DIR='/wrong root from rc'
        export CLAUDECODE=1
        export FORK_STARTUP_DIRECTORY="$PWD"
        """.write(to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let executable = root.appendingPathComponent("metadata probe")
        try """
        #!/bin/sh
        [ "$PWD" = "$FORK_STARTUP_DIRECTORY" ] || exit 11
        [ "$CLAUDE_CONFIG_DIR" = '/expected config' ] || exit 12
        [ -z "${CLAUDECODE-}" ] || exit 13
        cat >/dev/null
        printf '%s\\n' '{"type":"control_response","response":{"subtype":"success","request_id":"ctrlx-fork-defaults","response":{"effective":{"model":"opusplan"},"applied":{"model":"claude-sonnet-5-5"}}}}'
        """.write(to: executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let arguments = ClaudeForkDefaultModel.probeArguments(
            command: executable.path, shell: "/bin/zsh", projectPath: project.path,
            environment: ["CLAUDE_CONFIG_DIR": "/expected config"],
            unsetEnvironment: official ? ["ANTHROPIC_MODEL", "CLAUDE_CONFIG_DIR"] : []
        )
        let result = try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            try await ProcessRunner.liveValue.runWithExactEnvironment(
                "/usr/bin/script", ["-q", "/dev/null", "/usr/bin/env"] + arguments, ["HOME": root.path, "ZDOTDIR": root.path, "PATH": "/usr/bin:/bin", "ANTHROPIC_MODEL": "sonnet"],
                15, 100_000, Data()
            )
        }
        #expect(result.isSuccess)
        #expect(try ClaudeForkDefaultModel.parse(result.stdout) == (official ? "opusplan" : "haiku"))
    }

    @Test("Failed or truncated probes fail before launch", arguments: [false, true])
    func failedProbe(truncated: Bool) async {
        await withDependencies {
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                try ProcessResult(exitCode: truncated ? 0 : 1, stdout: Self.response(model: "target"), stderr: Data(), outputTruncated: truncated)
            }
        } operation: {
            await #expect(throws: AgentForkError.self) {
                try await ClaudeCodePluginCore().forkDefaultModel(command: "claude", projectPath: "/target", environment: [:], unsetEnvironment: [])
            }
        }
    }

    @Test("forkDefaultModel disables nonessential traffic, caches by config/env/file stamps, and invalidates on settings edit or failure")
    func forkDefaultModelCacheAndInvalidation() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ctrlx-claude-model-cache-\(UUID())")
        let configRoot = root.appendingPathComponent("claude-home", isDirectory: true)
        let projectDir = root.appendingPathComponent("project", isDirectory: true)
        let projectClaudeDir = projectDir.appendingPathComponent(".claude", isDirectory: true)
        try fm.createDirectory(at: configRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: projectClaudeDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let configSettings = configRoot.appendingPathComponent("settings.json")
        try Data(#"{"model":"sonnet"}"#.utf8).write(to: configSettings)
        let dirA = root.appendingPathComponent("bin-a", isDirectory: true)
        let dirB = root.appendingPathComponent("bin-b", isDirectory: true)
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        let binA = dirA.appendingPathComponent("claude")
        let binB = dirB.appendingPathComponent("claude")
        // Start with ONLY `binB` installed in `dirA:dirB` so `PATH` resolves `binB` first (for R09 shadowing test).
        try Data("#!/bin/sh\necho b\n".utf8).write(to: binB)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binB.path)

        let calls = LockIsolated(0)
        let failNext = LockIsolated(true)
        let returnedModel = LockIsolated("sonnet")
        let resolvedCmd = LockIsolated<String?>(binB.path)
        let resolvedPath = LockIsolated<String?>("\(dirA.path):\(dirB.path)")
        let capturedEnv = LockIsolated<[String: String]>([:])
        let core = ClaudeCodePluginCore()

        try await withDependencies {
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, env, _, _, _ in
                calls.withValue { $0 += 1 }
                capturedEnv.setValue(env)
                if failNext.value {
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("transient".utf8))
                }
                return try ProcessResult(
                    exitCode: 0,
                    stdout: Self.response(
                        model: returnedModel.value,
                        resolvedCommand: resolvedCmd.value,
                        resolvedPath: resolvedPath.value
                    ),
                    stderr: Data()
                )
            }
        } operation: {
            // 1. Failure is never cached.
            await #expect(throws: AgentForkError.self) {
                _ = try await core.forkDefaultModel(
                    command: "claude",
                    projectPath: projectDir.path,
                    environment: ["CLAUDE_CONFIG_DIR": configRoot.path],
                    unsetEnvironment: []
                )
            }
            #expect(calls.value == 1)
            #expect(capturedEnv.value["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] == "1")
            #expect(capturedEnv.value["DISABLE_AUTOUPDATER"] == "1")
            #expect(capturedEnv.value["DISABLE_TELEMETRY"] == "1")
            #expect(capturedEnv.value["DISABLE_ERROR_REPORTING"] == "1")

            // 2. Success with verified login-shell resolved executable is cached across identical calls.
            failNext.setValue(false)
            #expect(try await core.forkDefaultModel(
                command: "claude",
                projectPath: projectDir.path,
                environment: ["CLAUDE_CONFIG_DIR": configRoot.path],
                unsetEnvironment: []
            ) == "sonnet")
            #expect(calls.value == 2)
            #expect(try await core.forkDefaultModel(
                command: "claude",
                projectPath: projectDir.path,
                environment: ["CLAUDE_CONFIG_DIR": configRoot.path],
                unsetEnvironment: []
            ) == "sonnet")
            #expect(calls.value == 2)

            // 2b. R09: Replacing the login-shell resolved executable (`binB`) invalidates the cache immediately.
            try Data("#!/bin/sh\n# upgraded b\necho b2\n".utf8).write(to: binB, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binB.path)
            returnedModel.setValue("sonnet-after-upgrade")
            #expect(try await core.forkDefaultModel(
                command: "claude",
                projectPath: projectDir.path,
                environment: ["CLAUDE_CONFIG_DIR": configRoot.path],
                unsetEnvironment: []
            ) == "sonnet-after-upgrade")
            #expect(calls.value == 3)

            // 2b2. R09 (Round 2): Installing a higher-priority executable (`binA`) in an earlier
            //      PATH directory shadows `binB` WITHOUT changing `binB` or the PATH string ->
            //      cache MUST invalidate immediately and re-probe!
            try Data("#!/bin/sh\necho a-shadow\n".utf8).write(to: binA)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binA.path)
            resolvedCmd.setValue(binA.path)
            returnedModel.setValue("sonnet-from-higher-priority-dir")
            #expect(try await core.forkDefaultModel(
                command: "claude",
                projectPath: projectDir.path,
                environment: ["CLAUDE_CONFIG_DIR": configRoot.path],
                unsetEnvironment: []
            ) == "sonnet-from-higher-priority-dir")
            #expect(calls.value == 4)
            // Unchanged higher-priority `binA` now hits cache cleanly (preserved path).
            #expect(try await core.forkDefaultModel(
                command: "claude",
                projectPath: projectDir.path,
                environment: ["CLAUDE_CONFIG_DIR": configRoot.path],
                unsetEnvironment: []
            ) == "sonnet-from-higher-priority-dir")
            #expect(calls.value == 4)

            // 2b3. R09 (Round 3): Non-empty relative PATH entries (`./rel-bin` / `rel-bin`) resolve
            //      against `projectDir`, NOT Host CWD. Installing `<projectDir>/rel-bin/claude`
            //      must invalidate the cached absolute `binA` immediately; non-absolute workingDirectory
            //      returns `nil` to disable caching safely.
            let projectRelBinDir = projectDir.appendingPathComponent("rel-bin", isDirectory: true)
            try fm.createDirectory(at: projectRelBinDir, withIntermediateDirectories: true)
            let projectRelBin = projectRelBinDir.appendingPathComponent("claude")
            let relPathValue = "./rel-bin:\(dirA.path)"
            resolvedCmd.setValue(binA.path)
            resolvedPath.setValue(relPathValue)
            returnedModel.setValue("sonnet-before-rel-shadow")
            let callsBeforeRel = calls.value
            #expect(try await core.forkDefaultModel(
                command: "claude",
                projectPath: projectDir.path,
                environment: ["CLAUDE_CONFIG_DIR": configRoot.path, "CTRLX_TEST_REL": "1"],
                unsetEnvironment: []
            ) == "sonnet-before-rel-shadow")
            #expect(calls.value == callsBeforeRel + 1)
            // Cache hit before relative shadowing binary exists.
            #expect(try await core.forkDefaultModel(
                command: "claude",
                projectPath: projectDir.path,
                environment: ["CLAUDE_CONFIG_DIR": configRoot.path, "CTRLX_TEST_REL": "1"],
                unsetEnvironment: []
            ) == "sonnet-before-rel-shadow")
            #expect(calls.value == callsBeforeRel + 1)

            // Now install `<projectDir>/rel-bin/claude` -> MUST invalidate cache immediately!
            try Data("#!/bin/sh\necho rel-shadow\n".utf8).write(to: projectRelBin)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: projectRelBin.path)
            let resolvedRelBin = URL(fileURLWithPath: projectRelBin.path).resolvingSymlinksInPath().path
            #expect(ClaudeForkDefaultModel.firstExecutablePath(
                command: "claude",
                pathEnv: relPathValue,
                workingDirectory: projectDir.path
            ) == resolvedRelBin)
            #expect(ClaudeForkDefaultModel.firstExecutablePath(
                command: "claude",
                pathEnv: "rel-bin:\(dirA.path)",
                workingDirectory: projectDir.path
            ) == resolvedRelBin)
            #expect(ClaudeForkDefaultModel.firstExecutablePath(
                command: "claude",
                pathEnv: relPathValue,
                workingDirectory: "relative/project"
            ) == nil)
            resolvedCmd.setValue(projectRelBin.path)
            returnedModel.setValue("sonnet-from-project-rel-bin")
            #expect(try await core.forkDefaultModel(
                command: "claude",
                projectPath: projectDir.path,
                environment: ["CLAUDE_CONFIG_DIR": configRoot.path, "CTRLX_TEST_REL": "1"],
                unsetEnvironment: []
            ) == "sonnet-from-project-rel-bin")
            #expect(calls.value == callsBeforeRel + 2)
            try? fm.removeItem(at: projectRelBin)
            resolvedCmd.setValue(binA.path)
            resolvedPath.setValue("\(dirA.path):\(dirB.path)")

            // 2c. R09: Unresolved command (`nil`), shell function/alias, or missing PATH marker is NEVER cached.
            for (nonPathResolution, pathVal) in [
                (nil as String?, "\(dirA.path):\(dirB.path)" as String?),
                ("claude", "\(dirA.path):\(dirB.path)"),
                ("alias claude='claude --model opus'", "\(dirA.path):\(dirB.path)"),
                (binA.path, nil),
            ] {
                resolvedCmd.setValue(nonPathResolution)
                resolvedPath.setValue(pathVal)
                returnedModel.setValue("uncached-1")
                let before = calls.value
                #expect(try await core.forkDefaultModel(
                    command: "claude-fn",
                    projectPath: projectDir.path,
                    environment: ["CLAUDE_CONFIG_DIR": configRoot.path],
                    unsetEnvironment: []
                ) == "uncached-1")
                returnedModel.setValue("uncached-2")
                #expect(try await core.forkDefaultModel(
                    command: "claude-fn",
                    projectPath: projectDir.path,
                    environment: ["CLAUDE_CONFIG_DIR": configRoot.path],
                    unsetEnvironment: []
                ) == "uncached-2")
                #expect(calls.value == before + 2)
            }
            resolvedCmd.setValue(binA.path)
            resolvedPath.setValue("\(dirA.path):\(dirB.path)")

            // 3. Modifying `<configRoot>/settings.json` invalidates the cache immediately.
            let beforeSettingsEdit = calls.value
            try Data(#"{"model":"opus","extra":true}"#.utf8).write(to: configSettings, options: .atomic)
            returnedModel.setValue("opus")
            #expect(try await core.forkDefaultModel(
                command: "claude",
                projectPath: projectDir.path,
                environment: ["CLAUDE_CONFIG_DIR": configRoot.path],
                unsetEnvironment: []
            ) == "opus")
            #expect(calls.value == beforeSettingsEdit + 1)

            // 4. Different provider credential/env misses cache cleanly.
            returnedModel.setValue("haiku")
            #expect(try await core.forkDefaultModel(
                command: "claude",
                projectPath: projectDir.path,
                environment: ["CLAUDE_CONFIG_DIR": configRoot.path, "ANTHROPIC_API_KEY": "sk-other"],
                unsetEnvironment: []
            ) == "haiku")
            #expect(calls.value == beforeSettingsEdit + 2)

            // 5. Adding project `.claude/settings.json` invalidates cache too.
            try Data(#"{"model":"opusplan"}"#.utf8).write(to: projectClaudeDir.appendingPathComponent("settings.json"))
            returnedModel.setValue("opusplan")
            #expect(try await core.forkDefaultModel(
                command: "claude",
                projectPath: projectDir.path,
                environment: ["CLAUDE_CONFIG_DIR": configRoot.path],
                unsetEnvironment: []
            ) == "opusplan")
            #expect(calls.value == beforeSettingsEdit + 3)

            // 6. applySettings clears the cache.
            _ = await core.applySettings(Data("{}".utf8))
            returnedModel.setValue("sonnet-after-apply")
            #expect(try await core.forkDefaultModel(
                command: "claude",
                projectPath: projectDir.path,
                environment: ["CLAUDE_CONFIG_DIR": configRoot.path],
                unsetEnvironment: []
            ) == "sonnet-after-apply")
            #expect(calls.value == beforeSettingsEdit + 4)
        }
    }

    @Test("Fast zero-alloc Claude JSONL splicer matches JSONSerialization semantics across normal, escaped, duplicate, surrogate, corrupt, and multi-chunk transcripts")
    func claudeFastJSONLSplicerAndStreamingCloneEdgeCases() throws {
        let srcID = "11111111-1111-4111-8111-111111111111"
        let dstID = "22222222-2222-4222-8222-222222222222"

        // 1. Mixed normal, uppercase match, nested sessionId untouched, escaped top-level key,
        //    escaped value, duplicate top-level sessionId, surrogate pair, CRLF, blank line, and trailing partial EOF.
        let transcript = [
            #"{"type":"user","sessionId":"11111111-1111-4111-8111-111111111111","message":{"nested":{"sessionId":"11111111-1111-4111-8111-111111111111"},"text":"hello/world 🎉"}}"#,
            #"{"type":"assistant","sessionId":"11111111-1111-4111-8111-111111111111","emoji":"\uD83D\uDE00","num":-12.5e+2}"# + "\r",
            "   \t  ",
            #"{"type":"user","\u0073essionId":"11111111-1111-4111-8111-111111111111","escapedKey":true}"#,
            #"{"type":"user","sessionId":"other-session-id","keep":true}"#,
            #"{"type":"assistant","sessionId":"11111111-1111-4111-8111-111111111111","incomplete"#,
        ].joined(separator: "\n")

        let rewritten = try ClaudeCrossAccountForkCloner.rewriteJSONLTranscript(
            Data(transcript.utf8),
            fromSessionID: srcID,
            toSessionID: dstID,
            requireNonEmpty: true
        )
        let transcriptText = try #require(String(bytes: rewritten, encoding: .utf8))
        let lines = transcriptText.split(separator: "\n")
        #expect(lines.count == 4) // blank line and trailing incomplete EOF fragment dropped

        let line0 = try #require(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        #expect(line0["sessionId"] as? String == dstID)
        let nested0 = (line0["message"] as? [String: Any])?["nested"] as? [String: Any]
        #expect(nested0?["sessionId"] as? String == srcID) // nested sessionId untouched

        let line1 = try #require(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        #expect(line1["sessionId"] as? String == dstID)
        #expect(line1["emoji"] as? String == "😀")

        let line2 = try #require(JSONSerialization.jsonObject(with: Data(lines[2].utf8)) as? [String: Any])
        #expect(line2["sessionId"] as? String == dstID)

        let line3 = try #require(JSONSerialization.jsonObject(with: Data(lines[3].utf8)) as? [String: Any])
        #expect(line3["sessionId"] as? String == "other-session-id")

        // 2. Non-final invalid UTF-8 or corrupted JSON fails closed.
        var badUTF8 = Data("{\"sessionId\":\"\(srcID)\"}\n".utf8)
        badUTF8.append(contentsOf: [0xC0, 0xAF, 0x0A]) // overlong UTF-8 before newline
        #expect(throws: AgentForkError.self) {
            _ = try ClaudeCrossAccountForkCloner.rewriteJSONLTranscript(badUTF8, fromSessionID: srcID, toSessionID: dstID, requireNonEmpty: true)
        }
        for corruptLine in [
            "{\"sessionId\":\"\(srcID)\",\"n\":01}\n", // leading zero
            "{\"sessionId\":\"\(srcID)\"} trailing\n", // trailing garbage
            "{\"sessionId\":\"\(srcID)\",\"bad\":\"\u{0001}\"}\n", // unescaped control char
        ] {
            #expect(throws: AgentForkError.self) {
                _ = try ClaudeCrossAccountForkCloner.rewriteJSONLTranscript(Data(corruptLine.utf8), fromSessionID: srcID, toSessionID: dstID, requireNonEmpty: true)
            }
        }

        // 3. Multi-chunk (>1 MB) streaming clone succeeds and corrupt clone leaves zero empty target dirs.
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ctrlx-claude-stream-\(UUID())")
        let srcRoot = root.appendingPathComponent("src", isDirectory: true)
        let dstRoot = root.appendingPathComponent("dst", isDirectory: true)
        let projDir = root.appendingPathComponent("work", isDirectory: true)
        try fm.createDirectory(at: projDir, withIntermediateDirectories: true)
        let encoded = ClaudeProjectPathEncoder.encode(projDir.path)
        let srcProjDir = srcRoot.appendingPathComponent("projects/\(encoded)", isDirectory: true)
        try fm.createDirectory(at: srcProjDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: dstRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let bigFile = srcProjDir.appendingPathComponent("\(srcID).jsonl")
        let chunkBody = String(repeating: "x", count: 8_192)
        var bigData = Data()
        for idx in 0..<150 {
            bigData.append(Data("{\"idx\":\(idx),\"sessionId\":\"\(srcID)\",\"payload\":\"\(chunkBody)\"}\n".utf8))
        }
        // R12: Include a >1 MB single JSONL line spanning >4 x 256 KiB read chunks,
        // plus a companion `<sourceSessionID>/subagents/sub.jsonl` file streamed via rewriteJSONLStream.
        let megaBody = String(repeating: "z", count: 1_100_000)
        bigData.append(Data("{\"idx\":150,\"sessionId\":\"\(srcID)\",\"mega\":\"\(megaBody)\"}\n".utf8))
        try bigData.write(to: bigFile)

        let srcCompanionSub = srcProjDir.appendingPathComponent("\(srcID)/subagents", isDirectory: true)
        try fm.createDirectory(at: srcCompanionSub, withIntermediateDirectories: true)
        let subFile = srcCompanionSub.appendingPathComponent("agent-1.jsonl")
        try Data("{\"sessionId\":\"\(srcID)\",\"role\":\"subagent\",\"body\":\"\(chunkBody)\"}\n".utf8).write(to: subFile)

        let clonedID = try ClaudeCrossAccountForkCloner.clone(.init(
            sourceSessionID: srcID,
            sourceFilePath: bigFile.path,
            targetConfigRoot: dstRoot.path,
            projectPath: projDir.path,
            sourceWorkingDirectory: projDir.path
        ))
        let clonedFile = dstRoot.appendingPathComponent("projects/\(encoded)/\(clonedID).jsonl")
        let clonedText = try String(contentsOf: clonedFile, encoding: .utf8)
        let clonedLines = clonedText.split(separator: "\n")
        #expect(clonedLines.count == 151)
        #expect(clonedLines.allSatisfy { $0.contains("\"sessionId\":\"\(clonedID)\"") })
        #expect(clonedLines.last?.count ?? 0 > 1_100_000)

        let clonedSubFile = dstRoot.appendingPathComponent("projects/\(encoded)/\(clonedID)/subagents/agent-1.jsonl")
        let clonedSubText = try String(contentsOf: clonedSubFile, encoding: .utf8)
        #expect(clonedSubText.contains("\"sessionId\":\"\(clonedID)\""))
        #expect(!clonedSubText.contains(srcID))

        // Corrupt source file cleans up genuinely empty newly created target project directory via atomic `rmdir`.
        let dstClean = root.appendingPathComponent("dst-clean", isDirectory: true)
        try fm.createDirectory(at: dstClean, withIntermediateDirectories: true)
        let corruptFile = srcProjDir.appendingPathComponent("corrupt.jsonl")
        try Data("{\"sessionId\":\"\(srcID)\"}\n{broken\n".utf8).write(to: corruptFile)
        #expect(throws: AgentForkError.self) {
            _ = try ClaudeCrossAccountForkCloner.clone(.init(
                sourceSessionID: srcID,
                sourceFilePath: corruptFile.path,
                targetConfigRoot: dstClean.path,
                projectPath: projDir.path,
                sourceWorkingDirectory: projDir.path
            ))
        }
        #expect(!fm.fileExists(atPath: dstClean.appendingPathComponent("projects/\(encoded)").path))

        // R10: Concurrent sibling file created inside newly created target project directory
        // BEFORE failure cleanup MUST survive untouched (atomic `rmdir` fails with ENOTEMPTY).
        let dstRace = root.appendingPathComponent("dst-race", isDirectory: true)
        try fm.createDirectory(at: dstRace, withIntermediateDirectories: true)
        let targetRaceProjDir = dstRace.appendingPathComponent("projects/\(encoded)", isDirectory: true)
        let siblingSessionFile = targetRaceProjDir.appendingPathComponent("sibling-session.jsonl")
        #expect(throws: AgentForkError.self) {
            _ = try ClaudeCrossAccountForkCloner.clone(
                .init(
                    sourceSessionID: srcID,
                    sourceFilePath: bigFile.path,
                    targetConfigRoot: dstRace.path,
                    projectPath: projDir.path,
                    sourceWorkingDirectory: projDir.path
                ),
                beforeCompanionCopy: {
                    // Simulate another concurrent Fork writing into the newly created shared project dir.
                    try Data("{\"sessionId\":\"sibling\"}\n".utf8).write(to: siblingSessionFile)
                    throw AgentForkError("Injected companion copy failure")
                }
            )
        }
        #expect(fm.fileExists(atPath: siblingSessionFile.path))
        #expect(try String(contentsOf: siblingSessionFile, encoding: .utf8) == "{\"sessionId\":\"sibling\"}\n")
        let remainingEntries = try fm.contentsOfDirectory(atPath: targetRaceProjDir.path)
        #expect(remainingEntries == ["sibling-session.jsonl"])
    }
}

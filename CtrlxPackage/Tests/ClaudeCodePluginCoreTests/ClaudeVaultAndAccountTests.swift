import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import ClaudeCodePluginCore
#if os(macOS)
    import CtrlxVaultCore
    import CtrlxVaultProtocol
#endif

#if os(macOS)
    struct ClaudeVaultAndAccountTests {
        private func makeTempDir(_ prefix: String) throws -> URL {
            let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        @Test
        func managedSubscriptionAccountSetsClaudeConfigDirScrubsAPIKeysAndSupportsLogout() async throws {
            let root = try makeTempDir("cx-claude")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            var k1 = try registry.allocateAccount(pluginID: "claude-code", alias: "Studio Max")
            k1.accountHint = "studio@example.test"
            try registry.registerAccount(k1)
            let k1Path = k1.path

            let settingsData = try JSONEncoder().encode(ClaudeCodeSettings(commandPath: "/opt/homebrew/bin/claude", autoRun: true))
            let sessionID = UUID().uuidString

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentForkHistoryClient.self].root = { _, _, _ in k1Path }
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
            } operation: {
                let core = ClaudeCodePluginCore()
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyClaudeHost()
                )
                let options = await core.providerOptions()
                #expect(options.contains(where: { $0.id == "anthropic" }))
                #expect(options.contains(where: { $0.id == "anthropic:k1" && $0.name == "Anthropic · Studio Max" }))

                let launch = try #require(await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "anthropic:k1"))
                #expect(launch.env["CLAUDE_CONFIG_DIR"] == k1Path)
                #expect(launch.env[AgentProviderEnvironment.markerKey] == "anthropic:k1")
                #expect(launch.unsetEnvironment.contains("ANTHROPIC_API_KEY"))
                #expect(launch.unsetEnvironment.contains("ANTHROPIC_AUTH_TOKEN"))
                #expect(launch.unsetEnvironment.contains("ANTHROPIC_BASE_URL"))

                // Default official subscription scrubs CLAUDE_CONFIG_DIR on fresh launch.
                let defaultLaunch = try #require(await core.commandForLaunch(projectPath: "/tmp/proj", providerID: "anthropic"))
                #expect(defaultLaunch.unsetEnvironment.contains("CLAUDE_CONFIG_DIR"))

                // Logout and resume succeeds for managed official subscription (`anthropic:k1`).
                let descriptor = AgentResumeDescriptor(
                    pluginID: "claude-code",
                    sessionID: sessionID,
                    projectPath: "/tmp/proj",
                    configurationRoot: k1Path,
                    usesDefaultConfiguration: false,
                    executable: "/opt/homebrew/bin/claude",
                    cliVersion: "2.1.100 (Claude Code)",
                    arguments: [],
                    providerID: "anthropic:k1"
                )
                let logoutLaunch = try await core.commandForLogoutAndResume(descriptor)
                #expect(logoutLaunch.command.command == "/bin/sh")
                #expect(logoutLaunch.command.args.last?.contains("'/opt/homebrew/bin/claude' 'auth' 'logout'") == true)
                #expect(logoutLaunch.command.env["CLAUDE_CONFIG_DIR"] == k1Path)
            }
        }

        @Test
        func vaultCustomProviderWrapsInCtrlXVaultWithZeroPlaintextKeyInEnv() async throws {
            let root = try makeTempDir("cx-claude-v")
            defer { try? FileManager.default.removeItem(at: root) }
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            try vaultStore.upsert(VaultProviderMetadata(
                pluginID: "claude-code",
                providerID: "deepseek",
                allowedBaseUrl: "https://api.deepseek.com/anthropic",
                authHeader: .anthropicAuthToken
            ))
            let profile = ClaudeProviderProfile(
                id: "deepseek",
                name: "DeepSeek",
                baseURL: "https://api.deepseek.com/anthropic",
                model: "deepseek-chat",
                models: ["deepseek-chat", "deepseek-reasoner"],
                authKind: .authToken,
                environmentKey: ClaudeProviderAuthKind.authToken.environmentKey,
                reasoningEffort: .high,
                contextWindowTokens: 128_000,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let settingsData = try JSONEncoder().encode(
                ClaudeCodeSettings(commandPath: "/opt/homebrew/bin/claude", autoRun: true, providers: [profile])
            )
            let fakeVault = root.appendingPathComponent("CtrlXVault")

            try await withDependencies {
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self].resolveBinaryURL = { fakeVault }
            } operation: {
                let core = ClaudeCodePluginCore()
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyClaudeHost()
                )

                let launch = try #require(await core.commandForLaunch(
                    projectPath: "/tmp/proj",
                    providerID: "deepseek",
                    overridingArguments: nil
                ))
                #expect(launch.command == fakeVault.path)
                #expect(launch.args.first == "proxy")
                #expect(launch.args.contains("--base-url-env"))
                #expect(launch.args.contains("ANTHROPIC_BASE_URL"))
                #expect(launch.args.contains("--env-key"))
                #expect(launch.args.contains("ANTHROPIC_AUTH_TOKEN"))
                #expect(launch.args.contains("--expect-url"))
                #expect(launch.args.contains("https://api.deepseek.com/anthropic"))
                #expect(launch.env["ANTHROPIC_AUTH_TOKEN"] == nil)
                #expect(launch.env["ANTHROPIC_API_KEY"] == nil)
                #expect(launch.env["ANTHROPIC_BASE_URL"] == nil)
                #expect(launch.env["ANTHROPIC_MODEL"] == "deepseek-chat")
                #expect(launch.env["CLAUDE_CODE_MAX_CONTEXT_TOKENS"] == "128000")
                #expect(launch.env[AgentProviderEnvironment.markerKey] == "deepseek")

                let models = await core.customProviderModelOptions(providerID: "deepseek")
                #expect(models?.map(\.id) == ["deepseek-chat", "deepseek-reasoner"])
            }
        }

        @Test
        func claudeProjectBindingOverridesGlobalDefaultAndCrossSubscriptionForkRejectedAndAuthMismatchBlocked() async throws {
            let root = try makeTempDir("cx-claude-r05-r06-r19")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let k1 = try registry.allocateAccount(pluginID: "claude-code", alias: "Studio")
            try registry.registerAccount(k1)
            let k2 = try registry.allocateAccount(pluginID: "claude-code", alias: "Backup")
            try registry.registerAccount(k2)
            try registry.setDefaultAccount(pluginID: "claude-code", identifier: "Studio")
            let proj = root.appendingPathComponent("bound-proj").path
            try registry.bindProject(pluginID: "claude-code", directory: proj, identifier: "Backup")

            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            // Mismatched Vault auth header (.anthropicAuthToken) vs profile (.apiKey) -> R19
            try vaultStore.upsert(VaultProviderMetadata(
                pluginID: "claude-code",
                providerID: "badauth",
                allowedBaseUrl: "https://api.example.com/anthropic",
                authHeader: .anthropicAuthToken
            ))
            let mismatchedProfile = ClaudeProviderProfile(
                id: "badauth",
                name: "BadAuth",
                baseURL: "https://api.example.com/anthropic",
                model: "claude-sonnet-4-6",
                authKind: .apiKey,
                environmentKey: ClaudeProviderAuthKind.apiKey.environmentKey,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let settingsData = try JSONEncoder().encode(
                ClaudeCodeSettings(
                    commandPath: "/opt/homebrew/bin/claude",
                    autoRun: true,
                    providers: [mismatchedProfile],
                    defaultProviderID: "badauth"
                )
            )
            let fakeVault = root.appendingPathComponent("CtrlXVault")
            let sessionID = UUID().uuidString.lowercased()
            let forkedID = UUID().uuidString.lowercased()
            let forkModelOutput = try ClaudeForkDefaultModelTests.response(model: "claude-sonnet-4-6")

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self].resolveBinaryURL = { fakeVault }
                $0[AgentForkHistoryClient.self].root = { _, _, _ in k1.path }
                $0[AgentForkHistoryClient.self].locate = { _, _, _ in
                    .init(root: k1.path, filePath: "\(k1.path)/projects/-tmp-proj/\(sessionID).jsonl")
                }
                $0[ClaudeForkCloneClient.self].cloneSession = { _ in forkedID }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: forkModelOutput, stderr: Data())
                }
            } operation: {
                let core = ClaudeCodePluginCore()
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyClaudeHost()
                )

                // R05: Project binding overrides global custom API default via commandForLaunch(projectPath:).
                let launch = try #require(await core.commandForLaunch(projectPath: proj))
                #expect(launch.env["CLAUDE_CONFIG_DIR"] == k2.path)
                #expect(launch.env[AgentProviderEnvironment.markerKey] == "anthropic:k2")

                // D03: Side-effect awareness scoped strictly to non-inherited official subscriptions.
                #expect(await core.forkHasSideEffects(for: "anthropic:k2", inheriting: false) == true)
                #expect(await core.forkHasSideEffects(for: "anthropic", inheriting: false) == true)
                #expect(await core.forkHasSideEffects(for: "anthropic:k2", inheriting: true) == false)
                #expect(await core.forkHasSideEffects(for: nil, inheriting: false) == false)
                #expect(await core.forkHasSideEffects(for: "badauth", inheriting: false) == false)

                let liveInvocation = AgentResumeInvocation(
                    executable: "/opt/homebrew/bin/claude",
                    arguments: ["--model", "claude-sonnet-4-5", "--effort", "low"],
                    configurationRoots: ["CLAUDE_CONFIG_DIR": k1.path],
                    providerID: "anthropic:k1",
                    modelSelection: .init(model: "claude-opus-4-6", effort: "high")
                )

                // Cross-subscription native Fork k1 -> k2 inherits live model & resumes cloned UUID.
                let k2Fork = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: proj,
                    targetProviderID: "anthropic:k2",
                    locatingWith: liveInvocation,
                    modelOptions: .init(policy: .inheritSource)
                )
                #expect(k2Fork.command.env["CLAUDE_CONFIG_DIR"] == URL(fileURLWithPath: k2.path).resolvingSymlinksInPath().path)
                #expect(k2Fork.command.env[AgentProviderEnvironment.markerKey] == "anthropic:k2")
                #expect(k2Fork.command.args.contains("--resume"))
                #expect(k2Fork.command.args.contains(forkedID))
                #expect(!k2Fork.command.args.contains("--fork-session"))
                #expect(k2Fork.command.args.contains("claude-opus-4-6"))
                #expect(k2Fork.command.args.contains("high"))
                #expect(k2Fork.createdSession?.targetAccountLabel == "Anthropic · Backup")
                #expect(k2Fork.createdSession?.sessionID == forkedID)

                // Cross-subscription k1 -> Default `anthropic` unsets CLAUDE_CONFIG_DIR and uses target default when requested.
                let defaultFork = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: proj,
                    targetProviderID: "anthropic",
                    locatingWith: AgentResumeInvocation(executable: "/opt/homebrew/bin/claude", arguments: [], configurationRoots: ["CLAUDE_CONFIG_DIR": k1.path], providerID: "anthropic:k1"),
                    modelOptions: .init(policy: .targetDefault)
                )
                #expect(defaultFork.command.env["CLAUDE_CONFIG_DIR"] == nil)
                #expect(defaultFork.unsetEnvironment.contains("CLAUDE_CONFIG_DIR"))
                #expect(defaultFork.createdSession?.targetUsesDefaultRoot == true)
                #expect(defaultFork.createdSession?.recoveryCommand.contains("--resume \(forkedID)") == true)

                // Missing live & startup model fails clearly on inheritSource.
                await #expect(throws: AgentForkPreflightError.self) {
                    _ = try await core.commandForFork(
                        sessionID: sessionID,
                        projectPath: proj,
                        targetProviderID: "anthropic:k2",
                        locatingWith: AgentResumeInvocation(executable: "/opt/homebrew/bin/claude", arguments: [], configurationRoots: ["CLAUDE_CONFIG_DIR": k1.path], providerID: "anthropic:k1"),
                        modelOptions: .init(policy: .inheritSource)
                    )
                }

                // Custom model + effort override passes explicit flags.
                let customFork = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: proj,
                    targetProviderID: "anthropic:k2",
                    locatingWith: liveInvocation,
                    modelOptions: .init(policy: .custom, selection: .init(model: "claude-sonnet-4-6", effort: "medium"))
                )
                #expect(customFork.command.args.contains("claude-sonnet-4-6"))
                #expect(customFork.command.args.contains("medium"))

                // R19: Mismatched authKind vs Vault metadata rejected before launch.
                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForLaunch(projectPath: "/tmp/other", providerID: "badauth")
                }

                // Decision 3: Removed-unpurged k1 -> built-in `anthropic` crosses cleanly into ~/.claude.
                _ = try registry.removeAccount(pluginID: "claude-code", id: k1.id, expectedPath: k1.path, purgeDirectory: false)
                let fromRemoved = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: proj,
                    targetProviderID: "anthropic",
                    locatingWith: liveInvocation,
                    modelOptions: .init(policy: .targetDefault)
                )
                #expect(fromRemoved.createdSession?.targetAccountLabel == "Anthropic (Default)")
                #expect(fromRemoved.unsetEnvironment.contains("CLAUDE_CONFIG_DIR"))
            }

            // Decision 3: Unmanaged folder -> built-in `anthropic` also crosses cleanly into Default ~/.claude.
            let manualFolder = root.appendingPathComponent("manual-extra-claude", isDirectory: true)
            try FileManager.default.createDirectory(at: manualFolder, withIntermediateDirectories: true)
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentForkHistoryClient.self].root = { _, _, _ in manualFolder.path }
                $0[AgentForkHistoryClient.self].locate = { _, _, _ in
                    .init(root: manualFolder.path, filePath: "\(manualFolder.path)/projects/-tmp-proj/\(sessionID).jsonl")
                }
                $0[ClaudeForkCloneClient.self].cloneSession = { _ in forkedID }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: forkModelOutput, stderr: Data())
                }
            } operation: {
                let core = ClaudeCodePluginCore()
                let manualFork = try await core.commandForFork(
                    sessionID: sessionID,
                    projectPath: proj,
                    targetProviderID: "anthropic"
                )
                #expect(manualFork.createdSession?.targetUsesDefaultRoot == true)
                #expect(manualFork.unsetEnvironment.contains("CLAUDE_CONFIG_DIR"))
                #expect(manualFork.command.args.contains("--resume"))
                #expect(manualFork.command.args.contains(forkedID))
            }
        }

        // MARK: - D06: Claude Cross-Account Cloner, Live Append Tolerance, Companion Rollback & Path Encoding

        @Test
        func claudePathEncoderAndClonerHandleUnicodeLongPathsLiveAppendsCompanionDirAndRollback() throws {
            let root = try makeTempDir("cx-cc-clone")
            defer { try? FileManager.default.removeItem(at: root) }

            // 1. Exact path encoding parity with Claude Code 2.1.356 (dots/spaces/Unicode/>200-char JS hash).
            let longPath = "/private/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/cx-enc-szy8gijg/"
                + String(repeating: "a", count: 80) + "/"
                + String(repeating: "b", count: 80) + "/"
                + String(repeating: "c", count: 80)
            let encodedLong = ClaudeProjectPathEncoder.encodeResolvedPath(longPath)
            #expect(encodedLong.hasSuffix("-1iqcjx"))
            #expect(encodedLong.count == 200 + 1 + "1iqcjx".count)
            #expect(ClaudeProjectPathEncoder.encodeResolvedPath("/tmp/项目_中文.dir") == "-tmp-------dir")

            // 2. Startup model extraction parser.
            #expect(ClaudeCodePluginCore.extractStartupModelSelection(from: ["--model", "claude-opus-4-6", "--effort=high"]) == .init(model: "claude-opus-4-6", effort: "high"))
            #expect(ClaudeCodePluginCore.extractStartupModelSelection(from: ["--permission-mode", "plan"]) == nil)

            // 3. Full clone with thinking block preservation, live-append trailing incomplete JSON line,
            //    and companion directory (subagents JSONL rewriting).
            let srcRoot = root.appendingPathComponent("src-claude", isDirectory: true)
            let dstRoot = root.appendingPathComponent("dst-claude", isDirectory: true)
            let workDir = root.appendingPathComponent("repo.work dir", isDirectory: true)
            let otherWorktree = root.appendingPathComponent("wt_feature", isDirectory: true)
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: otherWorktree, withIntermediateDirectories: true)

            let srcID = UUID().uuidString.lowercased()
            let dstID = UUID().uuidString.lowercased()
            let encodedSrc = ClaudeProjectPathEncoder.encode(workDir.path)
            let srcProjDir = srcRoot.appendingPathComponent("projects/\(encodedSrc)", isDirectory: true)
            let srcSubagents = srcProjDir.appendingPathComponent("\(srcID)/subagents", isDirectory: true)
            try FileManager.default.createDirectory(at: srcSubagents, withIntermediateDirectories: true)

            let srcFile = srcProjDir.appendingPathComponent("\(srcID).jsonl")
            let line1 = #"{"type":"user","uuid":"u1","parentUuid":null,"cwd":"\#(workDir.resolvingSymlinksInPath().path)","sessionId":"\#(srcID)","message":{"role":"user","content":"hi"}}"#
            let line2 = #"{"type":"assistant","uuid":"a1","parentUuid":"u1","cwd":"\#(workDir.resolvingSymlinksInPath().path)","sessionId":"\#(srcID)","message":{"role":"assistant","content":[{"type":"thinking","thinking":"deep","signature":"sig-abc"},{"type":"text","text":"hello"}]}}"#
            let partialTrailing = #"{"type":"progress","sessionId":"\#(srcID)","partial":true"# // no closing brace, no trailing newline
            let rawSource = Data((line1 + "\n" + line2 + "\n" + partialTrailing).utf8)
            try rawSource.write(to: srcFile)

            let subagentFile = srcSubagents.appendingPathComponent("agent-1.jsonl")
            try Data(#"{"type":"user","sessionId":"\#(srcID)","text":"sub"}"#.appending("\n").utf8).write(to: subagentFile)

            // 3a. Rollback on companion copy failure leaves target projects directory completely clean.
            let rollbackID = UUID().uuidString.lowercased()
            struct InjectedCopyError: Error {}
            #expect(throws: InjectedCopyError.self) {
                _ = try ClaudeCrossAccountForkCloner.clone(
                    .init(
                        sourceSessionID: srcID,
                        sourceFilePath: srcFile.path,
                        targetConfigRoot: dstRoot.path,
                        projectPath: otherWorktree.path
                    ),
                    newSessionID: rollbackID,
                    beforeCompanionCopy: { throw InjectedCopyError() }
                )
            }
            let encodedOther = ClaudeProjectPathEncoder.encode(otherWorktree.path)
            let dstOtherDir = dstRoot.appendingPathComponent("projects/\(encodedOther)", isDirectory: true)
            let leftover = (try? FileManager.default.contentsOfDirectory(atPath: dstOtherDir.path)) ?? []
            #expect(leftover.isEmpty)

            // 3b. Successful clone into worktree directory rewrites sessionId, drops partial trailing line,
            //     preserves thinking signature, clones companion subagent JSONL, and never copies srcID.
            let createdID = try ClaudeCrossAccountForkCloner.clone(
                .init(
                    sourceSessionID: srcID,
                    sourceFilePath: srcFile.path,
                    targetConfigRoot: dstRoot.path,
                    projectPath: otherWorktree.path
                ),
                newSessionID: dstID
            )
            #expect(createdID == dstID)
            #expect(try Data(contentsOf: srcFile) == rawSource) // source untouched!
            let dstFiles = try FileManager.default.contentsOfDirectory(atPath: dstOtherDir.path).sorted()
            #expect(dstFiles == [dstID, "\(dstID).jsonl"])
            let clonedText = try String(contentsOf: dstOtherDir.appendingPathComponent("\(dstID).jsonl"), encoding: .utf8)
            let clonedLines = clonedText.split(separator: "\n")
            #expect(clonedLines.count == 2)
            #expect(clonedText.contains("\"sessionId\":\"\(dstID)\""))
            #expect(!clonedText.contains(srcID))
            #expect(clonedText.contains("sig-abc"))
            let clonedSub = try String(contentsOf: dstOtherDir.appendingPathComponent("\(dstID)/subagents/agent-1.jsonl"), encoding: .utf8)
            #expect(clonedSub.contains(dstID))
            #expect(!clonedSub.contains(srcID))

            // 4. D06: ClaudeCodeScanner recognizes projects encoded with ClaudeProjectPathEncoder (dots & spaces).
            let configJSON = try JSONSerialization.data(withJSONObject: ["projects": [workDir.path: [:]]])
            try configJSON.write(to: srcRoot.appendingPathComponent(".claude.json"))
            let scanned = ClaudeCodeScanner().scan(home: root, additionalConfigFolders: [srcRoot.path])
            let match = try #require(scanned.first { $0.path == workDir.path })
            #expect(match.lastUsed != nil)

            // 5. R02: Symlinked target `projects` or project dir pointing to source is rejected with zero writes to source.
            let symlinkRoot1 = root.appendingPathComponent("claude-sym-projects", isDirectory: true)
            try FileManager.default.createDirectory(at: symlinkRoot1, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: symlinkRoot1.appendingPathComponent("projects"),
                withDestinationURL: srcRoot.appendingPathComponent("projects")
            )
            let srcContentsBefore = try FileManager.default.contentsOfDirectory(atPath: srcProjDir.path).sorted()
            #expect(throws: AgentForkError.self) {
                _ = try ClaudeCrossAccountForkCloner.clone(.init(
                    sourceSessionID: srcID,
                    sourceFilePath: srcFile.path,
                    targetConfigRoot: symlinkRoot1.path,
                    projectPath: workDir.path
                ))
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: srcProjDir.path).sorted() == srcContentsBefore)

            let symlinkRoot2 = root.appendingPathComponent("claude-sym-projdir", isDirectory: true)
            let symProjects = symlinkRoot2.appendingPathComponent("projects", isDirectory: true)
            try FileManager.default.createDirectory(at: symProjects, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: symProjects.appendingPathComponent(encodedSrc),
                withDestinationURL: srcProjDir
            )
            #expect(throws: AgentForkError.self) {
                _ = try ClaudeCrossAccountForkCloner.clone(.init(
                    sourceSessionID: srcID,
                    sourceFilePath: srcFile.path,
                    targetConfigRoot: symlinkRoot2.path,
                    projectPath: workDir.path
                ))
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: srcProjDir.path).sorted() == srcContentsBefore)

            // 6. R07: Mid-file invalid UTF-8 bytes fail cleanly; trailing non-newline UTF-8 fragment is tolerated;
            //    transcript with zero records matching `fromSessionID` is rejected.
            var midInvalidUTF8 = Data("{\"type\":\"user\",\"sessionId\":\"\(srcID)\"}\n".utf8)
            midInvalidUTF8.append(contentsOf: [0xFF, 0xFE, 0x0A])
            midInvalidUTF8.append(Data("{\"type\":\"assistant\",\"sessionId\":\"\(srcID)\"}\n".utf8))
            #expect(throws: AgentForkError.self) {
                _ = try ClaudeCrossAccountForkCloner.rewriteJSONLTranscript(
                    midInvalidUTF8,
                    fromSessionID: srcID,
                    toSessionID: dstID,
                    requireNonEmpty: true
                )
            }
            var trailingInvalidUTF8 = Data("{\"type\":\"user\",\"sessionId\":\"\(srcID)\"}\n".utf8)
            trailingInvalidUTF8.append(contentsOf: [0xC3]) // truncated 2-byte UTF-8 without trailing newline
            let trailingClean = try ClaudeCrossAccountForkCloner.rewriteJSONLTranscript(
                trailingInvalidUTF8,
                fromSessionID: srcID,
                toSessionID: dstID,
                requireNonEmpty: true
            )
            #expect(String(data: trailingClean, encoding: .utf8)?.contains(dstID) == true)

            let unrelatedSessionData = Data("{\"type\":\"file-history-snapshot\",\"messageId\":\"m1\"}\n".utf8)
            #expect(throws: AgentForkError.self) {
                _ = try ClaudeCrossAccountForkCloner.rewriteJSONLTranscript(
                    unrelatedSessionData,
                    fromSessionID: srcID,
                    toSessionID: dstID,
                    requireNonEmpty: true
                )
            }
        }

        // MARK: - R03/R04/R06/R11/R12: Claude Model Preservation, Explicit Inherit, Recovery Execution & Matrix

        @Test
        func claudePreservesSourceProviderHonorsExplicitInheritValidatesEffortAndExecutesRecoveryAcrossWorktree() async throws {
            let root = try makeTempDir("cx-claude-r1-fix")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let k1 = try registry.allocateAccount(pluginID: "claude-code", alias: "Primary")
            try registry.registerAccount(k1)
            let k2 = try registry.allocateAccount(pluginID: "claude-code", alias: "Secondary")
            try registry.registerAccount(k2)
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            try vaultStore.upsert(VaultProviderMetadata(
                pluginID: "claude-code",
                providerID: "deepseek",
                allowedBaseUrl: "https://api.deepseek.com/anthropic",
                authHeader: .anthropicAuthToken
            ))
            let deepseek = ClaudeProviderProfile(
                id: "deepseek",
                name: "DeepSeek",
                baseURL: "https://api.deepseek.com/anthropic",
                model: "deepseek-chat",
                authKind: .authToken,
                environmentKey: ClaudeProviderAuthKind.authToken.environmentKey,
                reasoningEffort: .medium,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let fakeVault = root.appendingPathComponent("CtrlXVault")
            let workDir = root.appendingPathComponent("repo", isDirectory: true)
            let otherDir = root.appendingPathComponent("repo worktree", isDirectory: true)
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)

            let srcID = UUID().uuidString.lowercased()
            let encodedWork = ClaudeProjectPathEncoder.encode(workDir.path)
            let k1ProjectDir = URL(fileURLWithPath: k1.path).appendingPathComponent("projects/\(encodedWork)", isDirectory: true)
            try FileManager.default.createDirectory(at: k1ProjectDir, withIntermediateDirectories: true)
            let k1SrcFile = k1ProjectDir.appendingPathComponent("\(srcID).jsonl")
            try Data("{\"type\":\"user\",\"sessionId\":\"\(srcID)\",\"cwd\":\"\(workDir.path)\"}\n".utf8).write(to: k1SrcFile)

            // Fake claude probe that verifies recoveryCommand runs in the target PWD with clean env and finds the cloned file!
            let fakeClaude = root.appendingPathComponent("fake-claude")
            let probeScript = #"""
            #!/bin/sh
            if [ "$1" != "--resume" ]; then exit 21; fi
            SID="$2"
            if [ -n "${ANTHROPIC_API_KEY-}" ] || [ -n "${ANTHROPIC_AUTH_TOKEN-}" ] || [ -n "${ANTHROPIC_BASE_URL-}" ]; then
                echo "API env leaked" >&2
                exit 22
            fi
            printf 'PWD=%s\nDIR=%s\nSID=%s\n' "$PWD" "${CLAUDE_CONFIG_DIR-UNSET}" "$SID"
            """#
            try Data(probeScript.utf8).write(to: fakeClaude)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeClaude.path)

            let settingsData = try JSONEncoder().encode(ClaudeCodeSettings(
                commandPath: fakeClaude.path,
                autoRun: false,
                providers: [deepseek]
            ))
            let forkModelOutput = try ClaudeForkDefaultModelTests.response(model: "claude-sonnet-4-6")

            // 1. R03 + R04 + R11 checks on ClaudeCodePluginCore
            let cloneCount = LockIsolated(0)
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self].resolveBinaryURL = { fakeVault }
                $0[AgentForkHistoryClient.self].root = { _, _, _ in k1.path }
                $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: k1.path, filePath: k1SrcFile.path) }
                $0[ClaudeForkCloneClient.self].cloneSession = { req in
                    cloneCount.withValue { $0 += 1 }
                    return try ClaudeCrossAccountForkCloner.clone(req)
                }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: forkModelOutput, stderr: Data())
                }
            } operation: {
                let core = ClaudeCodePluginCore()
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyClaudeHost()
                )
                let vaultSourceInv = AgentResumeInvocation(
                    executable: fakeClaude.path,
                    arguments: [],
                    configurationRoots: ["CLAUDE_CONFIG_DIR": k1.path],
                    providerID: "deepseek",
                    modelSelection: .init(model: "claude-opus-4-6", effort: "high")
                )

                // R03: Explicit Current CLI configuration (`targetProviderID == nil`) MUST NOT
                // re-apply source Vault Provider `deepseek` even when model/effort policy is set.
                for cliPolicy in [
                    AgentForkModelOptions(policy: .targetDefault),
                    AgentForkModelOptions(policy: .inheritSource),
                    AgentForkModelOptions(policy: .custom, selection: .init(model: "claude-sonnet-4-6", effort: "high")),
                ] {
                    let currentCLI = try await core.commandForFork(
                        sessionID: srcID,
                        projectPath: workDir.path,
                        targetProviderID: nil,
                        locatingWith: vaultSourceInv,
                        modelOptions: cliPolicy
                    )
                    #expect(currentCLI.command.command == fakeClaude.path)
                    #expect(currentCLI.command.env[AgentProviderEnvironment.markerKey] == nil)
                    #expect(currentCLI.createdSession == nil)
                }

                // R03: When CLI/Host preserves source Provider (`targetProviderID == "deepseek"`),
                // model-only and effort-only Fork keep the Vault proxy and deepseek marker.
                let modelOnly = try await core.commandForFork(
                    sessionID: srcID,
                    projectPath: workDir.path,
                    targetProviderID: "deepseek",
                    locatingWith: vaultSourceInv,
                    modelOptions: .init(policy: .custom, selection: .init(model: "deepseek-reasoner", effort: "max"))
                )
                #expect(modelOnly.command.command == fakeVault.path)
                #expect(modelOnly.command.env[AgentProviderEnvironment.markerKey] == "deepseek")
                #expect(modelOnly.command.args.contains("deepseek-reasoner"))
                #expect(modelOnly.command.args.contains("max"))

                let effortOnly = try await core.commandForFork(
                    sessionID: srcID,
                    projectPath: workDir.path,
                    targetProviderID: "deepseek",
                    locatingWith: vaultSourceInv,
                    modelOptions: .init(policy: .inheritSource, customEffort: "xhigh")
                )
                #expect(effortOnly.command.command == fakeVault.path)
                #expect(effortOnly.command.env[AgentProviderEnvironment.markerKey] == "deepseek")
                #expect(effortOnly.command.args.contains("claude-opus-4-6"))
                #expect(effortOnly.command.args.contains("xhigh"))

                // R04: Explicit `.inheritSource` on custom API Provider inherits source model (unlike `nil` which keeps provider default).
                let explicitInheritCustom = try await core.commandForFork(
                    sessionID: srcID,
                    projectPath: workDir.path,
                    targetProviderID: "deepseek",
                    locatingWith: vaultSourceInv,
                    modelOptions: .init(policy: .inheritSource)
                )
                #expect(explicitInheritCustom.command.args.contains("claude-opus-4-6"))
                #expect(explicitInheritCustom.command.env["ANTHROPIC_MODEL"] == nil)

                let omittedPolicyCustom = try await core.commandForFork(
                    sessionID: srcID,
                    projectPath: workDir.path,
                    targetProviderID: "deepseek",
                    locatingWith: vaultSourceInv,
                    modelOptions: nil
                )
                #expect(omittedPolicyCustom.command.env["ANTHROPIC_MODEL"] == "deepseek-chat")

                // R11: Invalid effort & leading '-' model fail preflight BEFORE any clone occurs.
                await #expect(throws: AgentForkError.self) {
                    try await core.validateFork(
                        sessionID: srcID,
                        projectPath: otherDir.path,
                        locatingWith: vaultSourceInv,
                        inheriting: false,
                        targetProviderID: "anthropic:k2",
                        modelOptions: .init(policy: .custom, selection: .init(model: "claude-sonnet-4-6", effort: "turbo"))
                    )
                }
                await #expect(throws: AgentForkError.self) {
                    try await core.validateFork(
                        sessionID: srcID,
                        projectPath: otherDir.path,
                        locatingWith: vaultSourceInv,
                        inheriting: false,
                        targetProviderID: "anthropic:k2",
                        modelOptions: .init(policy: .custom, selection: .init(model: "--bad", effort: nil))
                    )
                }
                // R13: Source marked `anthropic` in a manual/non-default config root:
                // - `targetProviderID == nil` reports no side effects and never triggers cross-root clone.
                // - resolved `targetProviderID == "anthropic"` reports side effects and validates with 0 clones.
                let manualOfficialInv = AgentResumeInvocation(
                    executable: fakeClaude.path,
                    arguments: [],
                    configurationRoots: ["CLAUDE_CONFIG_DIR": k1.path],
                    providerID: "anthropic",
                    modelSelection: .init(model: "claude-opus-4-6", effort: "high")
                )
                #expect(await core.forkHasSideEffects(for: nil, inheriting: false) == false)
                let manualNilTarget = try await core.commandForFork(
                    sessionID: srcID,
                    projectPath: otherDir.path,
                    targetProviderID: nil,
                    locatingWith: manualOfficialInv,
                    modelOptions: .init(policy: .custom, selection: .init(model: "claude-sonnet-4-6", effort: "high"))
                )
                #expect(manualNilTarget.createdSession == nil)
                #expect(cloneCount.value == 0)

                #expect(await core.forkHasSideEffects(for: "anthropic", inheriting: false) == true)
                try await core.validateFork(
                    sessionID: srcID,
                    projectPath: workDir.path,
                    locatingWith: manualOfficialInv,
                    inheriting: false,
                    targetProviderID: "anthropic",
                    modelOptions: .init(policy: .custom, selection: .init(model: "claude-sonnet-4-6", effort: "high"))
                )
                #expect(cloneCount.value == 0)

                // R06 + R12: Live end-to-end cross-account clone into worktree/other dir + execute recoveryCommand from polluted shell!
                let liveCross = try await core.commandForFork(
                    sessionID: srcID,
                    projectPath: otherDir.path,
                    targetProviderID: "anthropic:k2",
                    locatingWith: vaultSourceInv,
                    modelOptions: .init(policy: .inheritSource)
                )
                let created = try #require(liveCross.createdSession)
                let expectedClonedPath = URL(fileURLWithPath: k2.path)
                    .appendingPathComponent("projects/\(ClaudeProjectPathEncoder.encode(otherDir.path))/\(created.sessionID).jsonl")
                #expect(FileManager.default.fileExists(atPath: expectedClonedPath.path))

                let recoveryResult = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                } operation: {
                    try await ProcessRunner.liveValue.runWithExactEnvironment(
                        "/bin/sh",
                        ["-c", created.recoveryCommand],
                        [
                            "PATH": "/usr/bin:/bin",
                            "CLAUDE_CONFIG_DIR": "/polluted/wrong-dir",
                            "ANTHROPIC_API_KEY": "leaked-key",
                            "ANTHROPIC_BASE_URL": "https://wrong.example",
                        ],
                        10,
                        65_536,
                        nil
                    )
                }
                #expect(recoveryResult.isSuccess)
                let resolvedOther = otherDir.resolvingSymlinksInPath().path
                let resolvedK2 = URL(fileURLWithPath: k2.path).resolvingSymlinksInPath().path
                #expect(recoveryResult.stdoutString.contains("PWD=\(resolvedOther)"))
                #expect(recoveryResult.stdoutString.contains("DIR=\(resolvedK2)"))
                #expect(recoveryResult.stdoutString.contains("SID=\(created.sessionID)"))
            }

            // R12: Default (~/.claude) -> managed k2 using live cloner (source file in temp dir simulating default root).
            let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").resolvingSymlinksInPath().path
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentForkHistoryClient.self].root = { _, _, _ in defaultRoot }
                $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: defaultRoot, filePath: k1SrcFile.path) }
                $0[ClaudeForkCloneClient.self] = .liveValue
                $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: forkModelOutput, stderr: Data())
                }
            } operation: {
                let core = ClaudeCodePluginCore()
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyClaudeHost()
                )
                let defaultToK2 = try await core.commandForFork(
                    sessionID: srcID,
                    projectPath: workDir.path,
                    targetProviderID: "anthropic:k2",
                    locatingWith: AgentResumeInvocation(
                        executable: fakeClaude.path,
                        arguments: ["--model", "claude-sonnet-4-6", "--effort", "high"],
                        configurationRoots: [:],
                        providerID: "anthropic"
                    ),
                    modelOptions: .init(policy: .inheritSource)
                )
                let created = try #require(defaultToK2.createdSession)
                let clonedPath = URL(fileURLWithPath: k2.path)
                    .appendingPathComponent("projects/\(ClaudeProjectPathEncoder.encode(workDir.path))/\(created.sessionID).jsonl")
                #expect(FileManager.default.fileExists(atPath: clonedPath.path))
                #expect(defaultToK2.command.args.contains("claude-sonnet-4-6"))
                #expect(defaultToK2.command.args.contains("high"))
            }

            // R06: Default target recoveryCommand includes `-u CLAUDE_CONFIG_DIR` and `cd '<otherDir>'`.
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentForkHistoryClient.self].root = { _, _, _ in k1.path }
                $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: k1.path, filePath: k1SrcFile.path) }
                $0[ClaudeForkCloneClient.self].cloneSession = { _ in UUID().uuidString.lowercased() }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: forkModelOutput, stderr: Data())
                }
            } operation: {
                let core = ClaudeCodePluginCore()
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyClaudeHost()
                )
                let toDefault = try await core.commandForFork(
                    sessionID: srcID,
                    projectPath: otherDir.path,
                    targetProviderID: "anthropic",
                    locatingWith: AgentResumeInvocation(executable: fakeClaude.path, arguments: [], configurationRoots: ["CLAUDE_CONFIG_DIR": k1.path], providerID: "anthropic:k1"),
                    modelOptions: .init(policy: .targetDefault)
                )
                let recovery = try #require(toDefault.createdSession?.recoveryCommand)
                #expect(recovery.contains("cd '\(otherDir.path)'"))
                #expect(recovery.contains("-u CLAUDE_CONFIG_DIR"))
                let result = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                } operation: {
                    try await ProcessRunner.liveValue.runWithExactEnvironment(
                        "/bin/sh",
                        ["-c", recovery],
                        ["PATH": "/usr/bin:/bin", "CLAUDE_CONFIG_DIR": "/polluted/wrong-dir", "ANTHROPIC_API_KEY": "bad"],
                        10,
                        65_536,
                        nil
                    )
                }
                #expect(result.isSuccess)
                #expect(result.stdoutString.contains("PWD=\(otherDir.resolvingSymlinksInPath().path)"))
                #expect(result.stdoutString.contains("DIR=UNSET"))
            }

            // R14: Consecutive cross-account, cross-directory Fork (A -> B -> A) must NOT be fooled
            // by the stale first-line `cwd=A` in B's transcript and must land under encode(A) in k1!
            let dirA = root.appendingPathComponent("workspace-a", isDirectory: true)
            let dirB = root.appendingPathComponent("workspace-b", isDirectory: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            let encA = ClaudeProjectPathEncoder.encode(dirA.path)
            let encB = ClaudeProjectPathEncoder.encode(dirB.path)
            #expect(encA != encB)

            let s1 = UUID().uuidString.lowercased()
            let k1DirA = URL(fileURLWithPath: k1.path).appendingPathComponent("projects/\(encA)", isDirectory: true)
            try FileManager.default.createDirectory(at: k1DirA, withIntermediateDirectories: true)
            let s1File = k1DirA.appendingPathComponent("\(s1).jsonl")
            try Data("{\"type\":\"user\",\"sessionId\":\"\(s1)\",\"cwd\":\"\(dirA.path)\"}\n".utf8).write(to: s1File)

            // Step 1: k1 (dirA) -> k2 (dirB) via live ClaudeCodePluginCore + live cloner
            let s2: String = try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentForkHistoryClient.self].root = { _, _, _ in k1.path }
                $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: k1.path, filePath: s1File.path) }
                $0[ClaudeForkCloneClient.self] = .liveValue
                $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: forkModelOutput, stderr: Data())
                }
            } operation: {
                let core = ClaudeCodePluginCore()
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyClaudeHost()
                )
                let forkAB = try await core.commandForFork(
                    sessionID: s1,
                    projectPath: dirB.path,
                    targetProviderID: "anthropic:k2",
                    locatingWith: AgentResumeInvocation(
                        executable: fakeClaude.path,
                        arguments: [],
                        configurationRoots: ["CLAUDE_CONFIG_DIR": k1.path],
                        providerID: "anthropic:k1",
                        workingDirectory: dirA.path
                    ),
                    modelOptions: .init(policy: .targetDefault)
                )
                return try #require(forkAB.createdSession?.sessionID)
            }
            let s2File = URL(fileURLWithPath: k2.path).appendingPathComponent("projects/\(encB)/\(s2).jsonl")
            #expect(FileManager.default.fileExists(atPath: s2File.path))
            // Confirm B's transcript still contains original first-line cwd=A (the R14 trigger!).
            #expect(try String(contentsOf: s2File, encoding: .utf8).contains(dirA.path))

            // Step 2: k2 (dirB) -> k1 (dirA) must write into k1/projects/<encA>/<s3>.jsonl, NOT <encB>!
            let s3: String = try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentForkHistoryClient.self].root = { _, _, _ in k2.path }
                $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: k2.path, filePath: s2File.path) }
                $0[ClaudeForkCloneClient.self] = .liveValue
                $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                    ProcessResult(exitCode: 0, stdout: forkModelOutput, stderr: Data())
                }
            } operation: {
                let core = ClaudeCodePluginCore()
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: settingsData, marketplaceSource: root),
                    host: DummyClaudeHost()
                )
                let forkBA = try await core.commandForFork(
                    sessionID: s2,
                    projectPath: dirA.path,
                    targetProviderID: "anthropic:k1",
                    locatingWith: AgentResumeInvocation(
                        executable: fakeClaude.path,
                        arguments: [],
                        configurationRoots: ["CLAUDE_CONFIG_DIR": k2.path],
                        providerID: "anthropic:k2",
                        workingDirectory: dirB.path
                    ),
                    modelOptions: .init(policy: .targetDefault)
                )
                return try #require(forkBA.createdSession?.sessionID)
            }
            #expect(FileManager.default.fileExists(atPath: k1DirA.appendingPathComponent("\(s3).jsonl").path))
            let wrongK1DirB = URL(fileURLWithPath: k1.path).appendingPathComponent("projects/\(encB)/\(s3).jsonl")
            #expect(!FileManager.default.fileExists(atPath: wrongK1DirB.path))

            // Step 3: Even when sourceWorkingDirectory is nil, cloning s2 (in encB with stale cwd=A) into dirA lands in encA.
            let s4 = try ClaudeCrossAccountForkCloner.clone(ClaudeForkCloneRequest(
                sourceSessionID: s2,
                sourceFilePath: s2File.path,
                targetConfigRoot: k1.path,
                projectPath: dirA.path,
                sourceWorkingDirectory: nil
            ))
            #expect(FileManager.default.fileExists(atPath: k1DirA.appendingPathComponent("\(s4).jsonl").path))
            #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: k1.path).appendingPathComponent("projects/\(encB)/\(s4).jsonl").path))

            // Step 4: Same-directory A -> A with verified sourceWorkingDirectory == dirA preserves custom source folder name.
            #expect(
                ClaudeCrossAccountForkCloner.resolveTargetProjectDirectoryName(
                    sourceProjectDirName: "legacy-custom-folder",
                    projectPath: dirA.path,
                    sourceWorkingDirectory: dirA.path
                ) == "legacy-custom-folder"
            )

            // R19 sibling: Claude read-only validateFork catches missing Vault Helper and
            // HTTPS URLs with query/fragment on both explicit and inherited custom Vault Providers
            // without reading Keychain secrets or triggering Touch ID.
            let queryClaude = ClaudeProviderProfile(
                id: "deepseek-query",
                name: "DeepSeek Query",
                baseURL: "https://api.deepseek.com/anthropic?foo=bar",
                model: "deepseek-chat",
                authKind: .authToken,
                environmentKey: ClaudeProviderAuthKind.authToken.environmentKey,
                reasoningEffort: .medium,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let fragClaude = ClaudeProviderProfile(
                id: "deepseek-frag",
                name: "DeepSeek Frag",
                baseURL: "https://api.deepseek.com/anthropic#frag",
                model: "deepseek-chat",
                authKind: .authToken,
                environmentKey: ClaudeProviderAuthKind.authToken.environmentKey,
                reasoningEffort: .medium,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let r19ClaudeSettings = try JSONEncoder().encode(ClaudeCodeSettings(
                commandPath: fakeClaude.path,
                autoRun: false,
                providers: [deepseek, queryClaude, fragClaude]
            ))
            let secretReads = LockIsolated(0)
            let claudeHelper = LockIsolated<URL?>(fakeVault)
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self].resolveBinaryURL = { claudeHelper.value }
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[AgentForkHistoryClient.self].root = { _, _, _ in k1.path }
                $0[SecretsService.self] = .inMemory()
                $0[SecretsService.self].loadSecret = { _ in
                    secretReads.withValue { $0 += 1 }
                    return nil
                }
            } operation: {
                let core = ClaudeCodePluginCore()
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: r19ClaudeSettings, marketplaceSource: root),
                    host: DummyClaudeHost()
                )
                for badID in ["deepseek-query", "deepseek-frag"] {
                    await #expect(throws: AgentProviderError.self) {
                        try await core.validateFork(
                            sessionID: srcID,
                            projectPath: workDir.path,
                            locatingWith: nil,
                            inheriting: false,
                            targetProviderID: badID,
                            modelOptions: nil
                        )
                    }
                }
                claudeHelper.setValue(nil)
                await #expect(throws: AgentProviderError.self) {
                    try await core.validateFork(
                        sessionID: srcID,
                        projectPath: workDir.path,
                        locatingWith: nil,
                        inheriting: false,
                        targetProviderID: "deepseek",
                        modelOptions: nil
                    )
                }
                await #expect(throws: AgentProviderError.self) {
                    try await core.validateFork(
                        sessionID: srcID,
                        projectPath: workDir.path,
                        locatingWith: AgentResumeInvocation(
                            executable: fakeClaude.path,
                            arguments: [],
                            configurationRoots: ["CLAUDE_CONFIG_DIR": k1.path],
                            providerID: "deepseek"
                        ),
                        inheriting: true,
                        targetProviderID: nil,
                        modelOptions: nil
                    )
                }
                #expect(secretReads.value == 0)
            }
        }

        // MARK: - R32: Legacy Non-Colon Provider IDs (`openai`, `account`) Remain Valid on Claude

        @Test
        func claudeAcceptsLegacyOpenAIAndAccountProviderIDsWhileRejectingReserved() {
            #expect(ClaudeCodeSettings.isValidProviderID("openai"))
            #expect(ClaudeCodeSettings.isValidProviderID("account"))
            #expect(!ClaudeCodeSettings.isValidProviderID("anthropic"))
            #expect(!ClaudeCodeSettings.isValidProviderID("anthropic:k1"))
            #expect(!ClaudeCodeSettings.isValidProviderID("openai:c1"))
            #expect(!ClaudeCodeSettings.isValidProviderID("account:foo"))
            #expect(!ManagedSubscriptionProviderID.isReservedCustomProviderID("openai", pluginID: "claude-code"))
            #expect(!ManagedSubscriptionProviderID.isReservedCustomProviderID("account", pluginID: "claude-code"))
            #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("anthropic", pluginID: "claude-code"))
        }

        @Test("3A: Official Anthropic model shortcuts fall back to legacy empty key without leaking to custom providers")
        func claudeOfficialModelShortcutsFallbackToLegacyEmptyKey() {
            let legacyEmpty = AgentModelShortcuts(models: ["claude-legacy"], efforts: ["low"])
            let explicitOfficial = AgentModelShortcuts(models: ["claude-official"])
            let custom = ClaudeProviderProfile(
                id: "deepseek",
                name: "DeepSeek",
                baseURL: "https://api.deepseek.example/anthropic",
                model: "deepseek-chat",
                authKind: .authToken,
                environmentKey: "ANTHROPIC_AUTH_TOKEN"
            )
            let withLegacy = ClaudeCodeSettings(providers: [custom], modelShortcutDefaults: ["": legacyEmpty])
            #expect(withLegacy.modelShortcuts(forProviderID: "anthropic") == legacyEmpty)
            #expect(withLegacy.modelShortcuts(forProviderID: "anthropic:k1") == legacyEmpty)
            #expect(withLegacy.modelShortcuts(forProviderID: nil) == legacyEmpty)
            #expect(withLegacy.modelShortcuts(forProviderID: "") == legacyEmpty)
            #expect(withLegacy.modelShortcuts(forProviderID: "deepseek") == .init())

            let withExplicit = ClaudeCodeSettings(providers: [custom], modelShortcutDefaults: ["": legacyEmpty, "anthropic": explicitOfficial])
            #expect(withExplicit.modelShortcuts(forProviderID: "anthropic") == explicitOfficial)
            #expect(withExplicit.modelShortcuts(forProviderID: "anthropic:k1") == explicitOfficial)
            #expect(withExplicit.modelShortcuts(forProviderID: nil) == explicitOfficial)
            #expect(withExplicit.modelShortcuts(forProviderID: "") == legacyEmpty)

            let freshOfficialOnly = ClaudeCodeSettings(providers: [custom], modelShortcutDefaults: ["anthropic": explicitOfficial])
            #expect(freshOfficialOnly.modelShortcuts(forProviderID: nil) == explicitOfficial)
            #expect(freshOfficialOnly.modelShortcuts(forProviderID: "") == .init())

            let withExplicitClear = ClaudeCodeSettings(providers: [custom], modelShortcutDefaults: ["": legacyEmpty, "anthropic": .init()])
            #expect(withExplicitClear.modelShortcuts(forProviderID: "anthropic") == .init())
            #expect(withExplicitClear.modelShortcuts(forProviderID: "anthropic:k1") == .init())
            #expect(withExplicitClear.modelShortcuts(forProviderID: nil) == .init())
            #expect(withExplicitClear.modelShortcuts(forProviderID: "") == legacyEmpty)
        }

        @Test("AC-3: Unconfigured Claude Auto falls back to Official default, preserves --here binding, and fails closed on corrupt registry or removed custom default")
        func unconfiguredClaudeOfficialFallbackAndFailClosed() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-ac3-claude-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let boundDir = root.appendingPathComponent("bound", isDirectory: true)
            try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let k1 = try registry.allocateAccount(pluginID: "claude-code", alias: "Work")
            try registry.registerAccount(k1)
            try registry.bindProject(pluginID: "claude-code", directory: boundDir.path, identifier: k1.id)

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
            } operation: {
                let core = ClaudeCodePluginCore()
                try await core.initialize(
                    PluginEnv(
                        pluginRoot: root,
                        stateDir: root,
                        appVersion: "1.0.0",
                        settings: try JSONEncoder().encode(ClaudeCodeSettings(commandPath: "claude")),
                        marketplaceSource: root
                    ),
                    host: DummyClaudeHost()
                )

                // 1. Unconfigured Auto in unbound dir -> Official default ("anthropic") with full env scrub.
                let official = try #require(try await core.commandForLaunch(projectPath: root.path, providerID: nil))
                #expect(official.env[AgentProviderEnvironment.markerKey] == ClaudeCodeSettings.builtInProviderID)
                #expect(official.unsetEnvironment.contains("ANTHROPIC_BASE_URL"))
                #expect(official.unsetEnvironment.contains("ANTHROPIC_API_KEY"))
                #expect(official.unsetEnvironment.contains("ANTHROPIC_AUTH_TOKEN"))
                #expect(official.unsetEnvironment.contains("ANTHROPIC_MODEL"))
                #expect(official.unsetEnvironment.contains("CLAUDE_CODE_MAX_CONTEXT_TOKENS"))
                #expect(official.unsetEnvironment.contains("CLAUDE_CONFIG_DIR"))

                // 2. Preserved path: `--here` binding wins over Official default.
                let bound = try #require(try await core.commandForLaunch(projectPath: boundDir.path, providerID: nil))
                #expect(bound.env[AgentProviderEnvironment.markerKey] == k1.providerID)
                #expect(bound.env["CLAUDE_CONFIG_DIR"] == k1.path)

                // 3. Fail-closed: Deleted custom defaultProviderID throws instead of switching to Official.
                _ = await core.applySettings(try JSONEncoder().encode(ClaudeCodeSettings(
                    commandPath: "claude",
                    defaultProviderID: "removed-custom"
                )))
                await #expect(throws: AgentProviderError.self) {
                    _ = try await core.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                // 4. Fail-closed: Corrupt accounts.json throws instead of switching to Official.
                _ = await core.applySettings(try JSONEncoder().encode(ClaudeCodeSettings(commandPath: "claude")))
                try Data("{ bad json".utf8).write(to: registry.accountsFileURL, options: .atomic)
                await #expect(throws: Error.self) {
                    _ = try await core.commandForLaunch(projectPath: boundDir.path, providerID: nil)
                }
            }
        }

        @Test("R01: Corrupt or 0-byte Claude settings fail closed on launch while absent settings uses Official default")
        func r01CorruptAndEmptySettingsFailClosedWhileMissingSettingsUsesOfficialDefault() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-r01-claude-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
            } operation: {
                let corruptCore = ClaudeCodePluginCore()
                try await corruptCore.initialize(
                    PluginEnv(
                        pluginRoot: root,
                        stateDir: root,
                        appVersion: "1.0.0",
                        settings: Data(#"{"default_provider_id":"team","providers":{}}"#.utf8),
                        marketplaceSource: root
                    ),
                    host: DummyClaudeHost()
                )
                await #expect(throws: AgentProviderError.self) {
                    _ = try await corruptCore.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                let zeroByteCore = ClaudeCodePluginCore()
                try await zeroByteCore.initialize(
                    PluginEnv(
                        pluginRoot: root,
                        stateDir: root,
                        appVersion: "1.0.0",
                        settings: Data(" ".utf8),
                        marketplaceSource: root
                    ),
                    host: DummyClaudeHost()
                )
                await #expect(throws: AgentProviderError.self) {
                    _ = try await zeroByteCore.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                let badApply = await corruptCore.applySettings(Data(#"{"default_provider_id":"team","providers":{}}"#.utf8))
                if case .error = badApply {
                    // Expected
                } else {
                    Issue.record("Expected applySettings to reject malformed providers object")
                }
                let goodApply = await corruptCore.applySettings(try JSONEncoder().encode(ClaudeCodeSettings(commandPath: "claude")))
                if case .applied = goodApply {
                    // Expected
                } else {
                    Issue.record("Expected valid applySettings to succeed")
                }
                let recovered = try #require(try await corruptCore.commandForLaunch(projectPath: root.path, providerID: nil))
                #expect(recovered.env[AgentProviderEnvironment.markerKey] == ClaudeCodeSettings.builtInProviderID)

                // Fresh install (`Data()`, representing ENOENT) launches Official default cleanly.
                let freshCore = ClaudeCodePluginCore()
                try await freshCore.initialize(
                    PluginEnv(
                        pluginRoot: root,
                        stateDir: root,
                        appVersion: "1.0.0",
                        settings: Data(),
                        marketplaceSource: root
                    ),
                    host: DummyClaudeHost()
                )
                let freshLaunch = try #require(try await freshCore.commandForLaunch(projectPath: root.path, providerID: nil))
                #expect(freshLaunch.env[AgentProviderEnvironment.markerKey] == ClaudeCodeSettings.builtInProviderID)

                // R01 (Round 2): Valid boot -> GUI `applySettings` rejection preserves valid state,
                // while external `reloadSettingsFromDisk` corruption blocks launch until valid reload.
                let badGUISave = await freshCore.applySettings(Data(#"{"default_provider_id":"team","providers":{}}"#.utf8))
                if case .error = badGUISave {
                    // Expected
                } else {
                    Issue.record("Expected GUI applySettings to reject malformed settings")
                }
                let stillWorksAfterGUIRollback = try #require(try await freshCore.commandForLaunch(projectPath: root.path, providerID: nil))
                #expect(stillWorksAfterGUIRollback.env[AgentProviderEnvironment.markerKey] == ClaudeCodeSettings.builtInProviderID)

                let badExternalReload = await freshCore.reloadSettingsFromDisk(Data(#"{"default_provider_id":"team","providers":{}}"#.utf8))
                if case .error = badExternalReload {
                    // Expected
                } else {
                    Issue.record("Expected external reloadSettingsFromDisk to reject malformed settings")
                }
                await #expect(throws: AgentProviderError.self) {
                    _ = try await freshCore.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                let recoveredExternalReload = await freshCore.reloadSettingsFromDisk(Data("{}".utf8))
                if case .applied = recoveredExternalReload {
                    // Expected
                } else {
                    Issue.record("Expected valid external reload to recover launch")
                }
                let recoveredAgain = try #require(try await freshCore.commandForLaunch(projectPath: root.path, providerID: nil))
                #expect(recoveredAgain.env[AgentProviderEnvironment.markerKey] == ClaudeCodeSettings.builtInProviderID)
            }
        }
    }

    private actor DummyClaudeHost: PluginHost {
        func emit(_: PluginEvent) async { }
        func emit(_: PluginEvent, origin _: PluginEventOrigin?) async { }
        func setProjects(_: [AgentProject]) async { }
        func sendText(sessionID _: String, _: String) async { }
        func sendKeys(sessionID _: String, _: [TmuxKey]) async { }
        func log(_: LogLine) async { }
        func agentPanesIfAvailable() async -> [String]? { nil }
        func eventOrigin(paneID _: String) async -> PluginEventOrigin? { nil }
    }
#endif

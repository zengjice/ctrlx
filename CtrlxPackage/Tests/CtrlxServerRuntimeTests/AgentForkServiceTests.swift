import CtrlxLoopbackTestSupport
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import CtrlxVaultCore
import CtrlxVaultProtocol
import Dependencies
import Foundation
import PiPluginCore
import Testing
@testable import AntigravityPluginCore
@testable import CodexPluginCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

private actor ForkTestCore: AgentProviderForking {
    nonisolated let forkHasSideEffects: Bool

    init(forkHasSideEffects: Bool = false) {
        self.forkHasSideEffects = forkHasSideEffects
    }

    func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch {
        AgentForkLaunch(command: LaunchCommand(command: "codex", args: ["fork", sessionID, "-C", projectPath], env: ["CODEX_HOME": "/config"]))
    }

    func commandForFork(sessionID: String, projectPath: String, targetProviderID _: String?) async throws -> AgentForkLaunch {
        try await commandForFork(sessionID: sessionID, projectPath: projectPath)
    }

    func commandForLaunch(projectPath _: String) async -> LaunchCommand? {
        nil
    }

    func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
    func handleIngress(_: IngressFrame) async -> PluginEvent? {
        nil
    }

    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
    func refreshProjects() async { }
    func install(configRoot _: String?) async throws -> InstallResult {
        .alreadyInstalled
    }

    func uninstall(configRoot _: String?) async throws { }
    func installStatus(configRoot _: String?) async -> PluginInstallStatus {
        .installed(version: "1")
    }

    func applySettings(_: Data) async -> SettingsResult {
        .applied
    }

    func shutdown() async { }
}

@MainActor
final private class ForkFixture {
    let original: AgentForkSource
    var current: AgentForkSource?
    var launches: [(session: String, name: String, preparation: RoomLaunchPreparation)] = []
    var refreshes = 0
    var launchSources: [AgentForkSource] = []
    var launchProviders: [String?] = []
    var inheritedSources: [AgentForkSource] = []
    var launchInheritance: [Bool] = []
    var changesDuringInheritance = false
    var rejectPlacement = false

    init() throws {
        self.original = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "source", tmuxWindowId: "@7", currentPath: "/repo 'quoted'/src",
            agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: UUID().uuidString
        )))
        self.current = original
    }

    func service(failsLaunch: Bool = false, nativeCopy: Bool = false) -> AgentForkService {
        let core = ForkTestCore(forkHasSideEffects: nativeCopy)
        return AgentForkService(
            source: {
                MainActor.preconditionIsolated()
                return $0 == self.current?.paneID ? self.current : nil
            },
            core: { _ in
                MainActor.preconditionIsolated()
                return core
            },
            refresh: {
                MainActor.preconditionIsolated()
                await Task.detached { }.value
                MainActor.preconditionIsolated()
                self.refreshes += 1
            },
            inherit: { source, directory in
                self.inheritedSources.append(source)
                await Task.detached { }.value
                if self.changesDuringInheritance {
                    self.current = nil
                }
                return AgentForkLaunch(command: LaunchCommand(command: "source-agent", args: ["fork", source.sessionID, "-C", directory], env: ["CODEX_HOME": "/source/config"]))
            },
            launch: { source, name, preparation, providerID, _, inherited in
                if self.rejectPlacement {
                    throw OrbieSessionPlacement.NotStarted(reason: "Ambiguous destination")
                }
                self.launchInheritance.append(inherited)
                MainActor.preconditionIsolated()
                await Task.detached { }.value
                MainActor.preconditionIsolated()
                self.launches.append((source.sessionName, name, preparation))
                self.launchSources.append(source)
                self.launchProviders.append(providerID)
                if failsLaunch {
                    throw AgentForkError("Window created (%99), but Agent launch failed. Check that tab before retrying.")
                }
                return "%99"
            }
        )
    }
}

private actor ForkBackgroundCaller {
    func run(service: AgentForkService, source: AgentForkSource, usingWorktree: Bool) async throws -> String {
        let prepared = try await service.prepare(source)
        return try await service.fork(.init(source: source, worktree: usingWorktree ? .init(name: "new", expectedHead: prepared.worktree?.head ?? "") : nil))
    }
}

@MainActor
struct AgentForkServiceTests {
    @Test(arguments: [nil, "1.5.32"] as [String?], [true, false])
    func unprovenAntigravitySourceStopsBeforeWorktreeAndACP(version: String?, inherit: Bool) async throws {
        let source = try #require(AgentForkSource(pane: .init(
            paneId: "%1", sessionName: "source", tmuxWindowId: "@1", currentPath: "/project",
            agentSession: .init(paneId: "%1", pluginID: "antigravity"), claudeSessionID: UUID().uuidString
        )))
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: ["--no-server"], version: version)
        let service = AgentForkService(source: { _ in source }, core: { _ in core }, refresh: { }, inherit: { _, directory in
            try await core.commandForFork(sessionID: source.sessionID, projectPath: directory, inheriting: invocation)
        }, sourceInvocation: { _ in invocation }, launch: { _, _, _, _, _, _ in
            Issue.record("Unsafe source launched a new terminal")
            return "%2"
        })
        await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].create = { _, _ in
                Issue.record("Unsafe source created a worktree")
                return "/project/.worktrees/child"
            }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                Issue.record("Unsafe source mutated native history")
                return UUID().uuidString
            }
        } operation: {
            for worktree in [nil, ForkAgentSession.Worktree(name: "child", expectedHead: "abc")] {
                do {
                    _ = try await service.fork(.init(source: source, worktree: worktree, inheritsSourceConfiguration: inherit))
                    Issue.record("An unproven source was allowed to Fork")
                } catch {
                    #expect(error.localizedDescription.contains("standalone conversation"))
                }
            }
        }
    }

    @Test("Ordinary pi Fork locates history for preparation and every destination", arguments: ["default", "PI_CODING_AGENT_DIR", "PI_CODING_AGENT_SESSION_DIR"], ["same", "other", "worktree"])
    func piSourceHistory(environmentKey: String, destination: String) async throws {
        let source = try #require(AgentForkSource(pane: .init(paneId: "%1", sessionName: "source", tmuxWindowId: "@1", currentPath: "/source", agentSession: .init(paneId: "%1", pluginID: "pi"), claudeSessionID: UUID().uuidString)))
        let history = environmentKey == "default" ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pi/agent/sessions").path : environmentKey == "PI_CODING_AGENT_DIR" ? "/profile/sessions" : "/profile"
        try await withDependencies {
            $0[PiSessionClient.self].find = { id, directory in
                #expect(id == source.sessionID && directory == history)
                return .init(id: id, path: history + "/source.jsonl", cwd: "/source", startupArguments: [])
            }
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].inspect = { _ in .init(repositoryRoot: "/source", primaryRoot: "/source", head: "abc", relativeDirectory: "", hasUncommittedChanges: false) }
            $0[AgentForkWorktreeClient.self].create = { _, _ in "/worktree" }
        } operation: {
            let core = PiPluginCore(sidecar: EchoPluginCore())
            var captures = 0
            var launches = 0
            let service = AgentForkService(source: { _ in source }, core: { _ in core }, refresh: { }, sourceInvocation: { actual in
                #expect(actual == source)
                captures += 1
                return .init(executable: "/source/bin/pi", arguments: [], configurationRoots: environmentKey == "default" ? [:] : [environmentKey: "/profile"])
            }, launch: { _, _, preparation, _, _, inherited in
                launches += 1
                #expect(!inherited)
                #expect(preparation.workingDirectory == (destination == "other" ? "/other" : destination == "worktree" ? "/worktree" : "/source"))
                #expect(preparation.launch?.command == "pi")
                #expect(preparation.launch?.args == ["--fork", history + "/source.jsonl"])
                return "%2"
            })
            _ = try await service.prepare(source)
            let request = ForkAgentSession(source: source, worktree: destination == "worktree" ? .init(name: "new", expectedHead: "abc") : nil, workingDirectory: destination == "other" ? "/other" : nil)
            #expect(try await service.fork(request) == "%2")
            #expect(launches == 1)
            #expect(captures == (destination == "worktree" ? 3 : 2))
        }
    }

    @Test("Inherited Fork is idempotent and rechecks source after configuration capture", arguments: [false, true])
    func inheritedFork(sourceChanges: Bool) async throws {
        let fixture = try ForkFixture()
        fixture.changesDuringInheritance = sourceChanges
        let service = fixture.service()
        try await withDependencies { $0[RoomDirectoryClient.self].resolve = { $0 } } operation: {
            let request = ForkAgentSession(source: fixture.original, windowName: "source-date", inheritsSourceConfiguration: true)
            if sourceChanges {
                await #expect(throws: AgentForkError.self) { try await service.fork(request) }
                #expect(fixture.launches.isEmpty)
            } else {
                _ = try await service.fork(request)
                _ = try await service.fork(request)
                #expect(fixture.launches.count == 1)
                #expect(fixture.launches.first?.preparation.launch?.command == "source-agent")
                #expect(fixture.launchInheritance == [true])
            }
            #expect(fixture.inheritedSources == [fixture.original])
        }
    }

    @Test("Inherited Fork uses the actual destination for the new Agent", arguments: [false, true])
    func inheritedDestination(worktree: Bool) async throws {
        let fixture = try ForkFixture()
        let service = fixture.service()
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].create = { _, _ in "/worktree" }
        } operation: {
            let request = ForkAgentSession(
                source: fixture.original, windowName: "branch",
                worktree: worktree ? .init(name: "branch", expectedHead: "head") : nil,
                workingDirectory: worktree ? nil : "/other", inheritsSourceConfiguration: true
            )
            _ = try await service.fork(request)
            let preparation = try #require(fixture.launches.first?.preparation)
            let directory = worktree ? "/worktree" : "/other"
            #expect(preparation.workingDirectory == directory)
            #expect(preparation.launch?.args.suffix(2) == ["-C", directory])
            #expect(fixture.launchInheritance == [true])
        }
    }

    @Test("Fork forwards the selected Provider to creation once, including cached retries", arguments: [nil, "openai", "custom"] as [String?])
    func launchProvider(providerID: String?) async throws {
        let fixture = try ForkFixture()
        let service = fixture.service()
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
        } operation: {
            let request = ForkAgentSession(source: fixture.original, targetProviderID: providerID)
            _ = try await service.fork(request)
            _ = try await service.fork(request)
            #expect(fixture.launchProviders == [providerID])
        }
    }

    @Test(
        "Restored source numbers cannot revive a Fork, preparation, checkout continuation or cached reply",
        arguments: ["before", "prepare", "directory", "worktree", "retry"],
        [false, true]
    )
    func workspaceReplacement(phase: String, restart: Bool) async throws {
        let fixture = try ForkFixture()
        let identity = WorkspacePaneIdentity(serverID: "1:2", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        func source(_ identity: WorkspacePaneIdentity?) throws -> AgentForkSource {
            try #require(AgentForkSource(pane: PaneState(
                paneId: fixture.original.paneID, sessionName: fixture.original.sessionName,
                tmuxWindowId: fixture.original.windowID, currentPath: fixture.original.workingDirectory,
                agentSession: .init(paneId: fixture.original.paneID, pluginID: fixture.original.pluginID),
                claudeSessionID: fixture.original.sessionID, workspaceIdentity: identity
            )))
        }
        let original = try source(identity)
        var replacementIdentity = identity
        if restart {
            replacementIdentity.serverID = "3:4"
        } else {
            replacementIdentity.paneID = UUID()
        }
        let replacement = try source(replacementIdentity)
        fixture.current = phase == "before" ? replacement : original
        let expected = try phase == "directory" ? source(nil) : original
        let service = fixture.service()
        let worktreePath = "/repo/.worktrees/new/src"
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { path in
                if phase == "directory" {
                    await MainActor.run { fixture.current = replacement }
                }
                return path
            }
            $0[AgentForkWorktreeClient.self].inspect = { path in
                if phase == "prepare" {
                    await MainActor.run { fixture.current = replacement }
                }
                return .init(repositoryRoot: path, primaryRoot: path, head: "abc", relativeDirectory: "", hasUncommittedChanges: false)
            }
            $0[AgentForkWorktreeClient.self].create = { _, _ in
                await MainActor.run { fixture.current = replacement }
                return worktreePath
            }
        } operation: {
            if phase == "prepare" {
                await #expect(throws: AgentForkError.self) { try await service.prepare(expected) }
            } else {
                let request = ForkAgentSession(source: expected, worktree: phase == "worktree" ? .init(name: "new", expectedHead: "abc") : nil)
                if phase == "retry" {
                    let created = try await service.fork(request)
                    #expect(created == "%99")
                    fixture.current = replacement
                }
                do {
                    _ = try await service.fork(request)
                    Issue.record("A reconstructed source must not complete an old Fork")
                } catch {
                    #expect(error is AgentForkError)
                    if phase == "worktree" {
                        #expect(error.localizedDescription.contains(worktreePath))
                    }
                }
            }
            #expect(fixture.launches.count == (phase == "retry" ? 1 : 0))
        }
    }

    @Test("Legacy Fork binds the current workspace before launch; contradictory transport identity is rejected")
    func legacyWorkspaceBinding() async throws {
        let fixture = try ForkFixture()
        let identity = WorkspacePaneIdentity(serverID: "1:2", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        fixture.current = try #require(AgentForkSource(pane: .init(
            paneId: fixture.original.paneID, sessionName: fixture.original.sessionName,
            tmuxWindowId: fixture.original.windowID, currentPath: fixture.original.workingDirectory,
            agentSession: .init(paneId: fixture.original.paneID, pluginID: fixture.original.pluginID),
            claudeSessionID: fixture.original.sessionID, workspaceIdentity: identity
        )))
        let service = fixture.service()
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
        } operation: {
            var stale = identity
            stale.serverID = "3:4"
            await #expect(throws: AgentForkError.self) {
                try await service.fork(.init(source: fixture.original), expectedWorkspacePane: stale)
            }
            #expect(fixture.launches.isEmpty)
            let result = try await service.fork(.init(source: fixture.original))
            #expect(result == "%99")
            #expect(fixture.launchSources.first?.workspaceIdentity == identity)
        }
    }

    @Test("Viewer background requests keep all Host callbacks on MainActor across suspension", arguments: [false, true])
    func callbackIsolation(usingWorktree: Bool) async throws {
        let fixture = try ForkFixture()
        let service = fixture.service()
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].inspect = { path in
                .init(repositoryRoot: path, primaryRoot: path, head: "abc", relativeDirectory: "", hasUncommittedChanges: false)
            }
            $0[AgentForkWorktreeClient.self].create = { _, _ in "/repo/.worktrees/new" }
        } operation: {
            let paneID = try await ForkBackgroundCaller().run(service: service, source: fixture.original, usingWorktree: usingWorktree)
            #expect(paneID == "%99")
            #expect(fixture.refreshes == (usingWorktree ? 3 : 2))
            #expect(fixture.launches.count == 1)
        }
    }

    @Test("Concurrent/repeated Viewer retries produce exactly one new pane, without modifying source state")
    func idempotency() async throws {
        let fixture = try ForkFixture()
        let service = fixture.service()
        let request = ForkAgentSession(source: fixture.original, windowName: "我的 Fork")
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
        } operation: {
            async let first = service.fork(request)
            async let second = service.fork(request)
            let pair = try await (first, second)
            #expect(pair.0 == "%99" && pair.1 == "%99")
            #expect(try await service.fork(request) == "%99")
            #expect(fixture.launches.count == 1)
            #expect(fixture.current == fixture.original)
            let (session, name, launch) = try #require(fixture.launches.first)
            #expect(session == "source")
            #expect(name == "我的 Fork")
            #expect(launch.workingDirectory == fixture.original.workingDirectory)
            let agentLaunch = try #require(try launch.agentLaunch(shell: "/bin/zsh", tmuxExecutable: "/fixture/tmux"))
            let payload = try #require(agentLaunch.payload.flatMap { Data(base64Encoded: $0) })
            let script = try #require(String(data: payload, encoding: .utf8))
            #expect(script.contains(fixture.original.sessionID))
            #expect(launch.launch?.env["CODEX_HOME"] == "/config")
            #expect(script.contains("export CODEX_HOME='/config'"))
            let changed = ForkAgentSession(requestID: request.requestID, source: fixture.original, worktree: .init(name: "another", expectedHead: "abc"))
            await #expect(throws: AgentForkError.self) { try await service.fork(changed) }
            let renamed = ForkAgentSession(requestID: request.requestID, source: fixture.original, windowName: "another name")
            await #expect(throws: AgentForkError.self) { try await service.fork(renamed) }
            #expect(fixture.launches.count == 1)
        }
    }

    @Test("Closed/switched source is rejected before directory or tmux mutations")
    func staleSource() async throws {
        let fixture = try ForkFixture()
        fixture.current = nil
        let service = fixture.service()
        await #expect(throws: AgentForkError.self) { try await service.fork(.init(source: fixture.original)) }
        #expect(fixture.launches.isEmpty)
    }

    @Test("Non-Git directories can fork normally, but preparation explains why worktree is unavailable")
    func nonGit() async throws {
        let fixture = try ForkFixture()
        let service = fixture.service()
        try await withDependencies {
            $0[AgentForkWorktreeClient.self].inspect = { _ in throw AgentForkError("Not a Git repository") }
            $0[RoomDirectoryClient.self].resolve = { $0 }
        } operation: {
            let prepared = try await service.prepare(fixture.original)
            #expect(prepared.worktree == nil)
            #expect(prepared.worktreeUnavailableReason == "Not a Git repository")
            #expect(try await service.fork(.init(source: fixture.original)) == "%99")
        }
    }

    @Test("Worktree launch uses the new cwd; source switches after checkout leave a reported worktree, not a wrong Agent")
    func revalidateAfterCheckout() async throws {
        for switchSource in [false, true] {
            let fixture = try ForkFixture()
            let service = fixture.service()
            let path = "/repo/.worktrees/new/src"
            try await withDependencies {
                $0[RoomDirectoryClient.self].resolve = { $0 }
                $0[AgentForkWorktreeClient.self].create = { _, _ in
                    if switchSource {
                        await MainActor.run { fixture.current = nil }
                    }
                    return path
                }
            } operation: {
                let request = ForkAgentSession(source: fixture.original, windowName: "new", worktree: .init(name: "new", expectedHead: "abc"))
                if switchSource {
                    do {
                        _ = try await service.fork(request)
                        Issue.record("A switched source must not launch")
                    } catch { #expect(error.localizedDescription.contains(path)) }
                    #expect(fixture.launches.isEmpty)
                } else {
                    let paneID = try await service.fork(request)
                    #expect(paneID == "%99")
                    #expect(fixture.launches.first?.name == "new")
                    #expect(fixture.launches.first?.preparation.workingDirectory == path)
                    #expect(fixture.launches.first?.preparation.launch?.args.suffix(2) == ["-C", path])
                }
            }
        }
    }

    @Test("Invalid or mismatched names are rejected before Host I/O or window creation")
    func invalidNames() async throws {
        let fixture = try ForkFixture()
        let service = fixture.service()
        for name in ["", " \t ", "line\nbreak"] {
            await #expect(throws: AgentForkError.self) {
                try await service.fork(.init(source: fixture.original, windowName: name))
            }
        }
        await #expect(throws: AgentForkError.self) {
            try await service.fork(.init(source: fixture.original, windowName: "other", worktree: .init(name: "new", expectedHead: "abc")))
        }
        for directory in ["", "relative", "~/line\nbreak"] {
            await #expect(throws: AgentForkError.self) {
                try await service.fork(.init(source: fixture.original, workingDirectory: directory))
            }
        }
        await #expect(throws: AgentForkError.self) {
            try await service.fork(.init(
                source: fixture.original,
                worktree: .init(name: "new", expectedHead: "abc"),
                workingDirectory: "/other"
            ))
        }
        #expect(fixture.refreshes == 0)
        #expect(fixture.launches.isEmpty)
    }

    @Test("Fork resolves and launches in an arbitrary Host directory without creating a worktree")
    func arbitraryDirectory() async throws {
        let fixture = try ForkFixture()
        let service = fixture.service()
        let requested = "~/Other Project"
        let resolved = "/Users/example/Other Project"
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { path in
                guard path == requested else { throw AgentForkError("Unexpected directory lookup: \(path)") }
                return resolved
            }
        } operation: {
            let request = ForkAgentSession(
                source: fixture.original,
                windowName: "elsewhere",
                workingDirectory: requested
            )
            #expect(try await service.fork(request) == "%99")
            let launch = try #require(fixture.launches.first)
            #expect(launch.name == "elsewhere")
            #expect(launch.preparation.workingDirectory == resolved)
            #expect(launch.preparation.launch?.args.suffix(2) == ["-C", resolved])
        }
    }

    @Test("Worktree conflicts create no pane; a corrected name and fresh request can succeed")
    func nameConflictRetry() async throws {
        let fixture = try ForkFixture()
        let service = fixture.service()
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].create = { _, request in
                if request.name == "existing" {
                    throw AgentForkError("Branch already exists: existing. Choose a different name.")
                }
                return "/repo/.worktrees/\(request.name)/src"
            }
        } operation: {
            let request = ForkAgentSession(source: fixture.original, windowName: "existing", worktree: .init(name: "existing", expectedHead: "abc"))
            for _ in 0..<2 {
                await #expect(throws: AgentForkError.self) { try await service.fork(request) }
            }
            #expect(fixture.launches.isEmpty)
            let corrected = ForkAgentSession(source: fixture.original, windowName: "available", worktree: .init(name: "available", expectedHead: "abc"))
            let paneID = try await service.fork(corrected)
            #expect(paneID == "%99")
            #expect(fixture.launches.count == 1)
            #expect(fixture.launches.first?.name == "available")
            #expect(fixture.launches.first?.preparation.workingDirectory == "/repo/.worktrees/available/src")
        }
    }

    @Test("A partial tmux launch failure is cached too, so retry never creates another pane")
    func partialLaunchFailure() async throws {
        let fixture = try ForkFixture()
        let service = fixture.service(failsLaunch: true)
        let request = ForkAgentSession(source: fixture.original)
        await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
        } operation: {
            for _ in 0..<2 {
                await #expect(throws: AgentForkError.self) { try await service.fork(request) }
            }
            #expect(fixture.launches.count == 1)
        }
    }

    @Test
    func targetedForkEvictsOnlyKnownPrelaunchFailures() async throws {
        let fixture = try ForkFixture()
        let service = fixture.service()
        let request = ForkAgentSession(source: fixture.original, workingDirectory: "/project", inheritsSourceConfiguration: true)
        await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { _ in throw AgentForkError("Directory unavailable") }
        } operation: {
            await #expect(throws: OrbieSessionPlacement.NotStarted.self) {
                try await service.fork(request, creationID: request.requestID)
            }
        }
        #expect(fixture.launches.isEmpty)
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
        } operation: {
            for _ in 0..<2 {
                let pane = try await service.fork(request, creationID: request.requestID)
                #expect(pane == "%99")
            }
        }
        #expect(fixture.launches.count == 1)
    }

    @Test(arguments: ["version", "lostReply", "unverifiedChild"])
    func targetedAntigravityForkRetriesOnlyBeforeACP(failure: String) async throws {
        let source = try #require(AgentForkSource(pane: .init(
            paneId: "%1", sessionName: "source", tmuxWindowId: "@1", currentPath: "/project",
            agentSession: .init(paneId: "%1", pluginID: "antigravity"), claudeSessionID: UUID().uuidString
        )))
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let request = ForkAgentSession(source: source, workingDirectory: "/project", inheritsSourceConfiguration: true)
        let child = UUID().uuidString
        let failing = LockIsolated(true)
        let copies = LockIsolated(0)
        var launches = 0
        let service = AgentForkService(source: { _ in source }, core: { _ in core }, refresh: { }, inherit: { source, directory in
            try await core.commandForFork(sessionID: source.sessionID, projectPath: directory, inheriting: .init(executable: "/fixture/agy", arguments: [], version: "1.5.26", processVersion: "1.5.26"))
        }, launch: { _, _, _, _, _, _ in
            launches += 1
            return "%2"
        })
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[ProcessRunner.self].run = { _, _, _, _ in
                let version = failing.value && failure == "version" ? "1.5.25" : "1.5.26"
                return .init(exitCode: 0, stdout: Data(version.utf8), stderr: Data())
            }
            $0[AntigravitySessionClient.self].verify = { _, id in
                if id == child && failing.value && failure == "unverifiedChild" {
                    throw AgentResumeConfigurationError("Child unavailable")
                }
            }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                copies.withValue { $0 += 1 }
                if failing.value && failure == "lostReply" {
                    throw AntigravityACPError.timeout
                }
                return child
            }
        } operation: {
            func fork() async throws -> String {
                try await service.fork(request, creationID: request.requestID)
            }
            if failure == "version" {
                await #expect(throws: OrbieSessionPlacement.NotStarted.self) { try await fork() }
                #expect(copies.value == 0 && launches == 0)
                failing.setValue(false)
                for _ in 0..<2 {
                    let pane = try await fork()
                    #expect(pane == "%2")
                }
                #expect(launches == 1)
            } else {
                await #expect(throws: (any Error).self) { try await fork() }
                failing.setValue(false)
                await #expect(throws: (any Error).self) { try await fork() }
                #expect(launches == 0)
            }
            #expect(copies.value == 1)
        }
    }

    @Test(arguments: [false, true])
    func placementFailureIsRetryableOnlyBeforeNativeCopy(nativeCopy: Bool) async throws {
        let fixture = try ForkFixture()
        let service = fixture.service(nativeCopy: nativeCopy)
        let request = ForkAgentSession(source: fixture.original, workingDirectory: "/project", inheritsSourceConfiguration: true)
        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
        } operation: {
            fixture.rejectPlacement = true
            if nativeCopy {
                await #expect(throws: AgentForkError.self) { try await service.fork(request, creationID: request.requestID) }
                fixture.rejectPlacement = false
                await #expect(throws: AgentForkError.self) { try await service.fork(request, creationID: request.requestID) }
                #expect(fixture.inheritedSources.count == 1 && fixture.launches.isEmpty)
            } else {
                await #expect(throws: OrbieSessionPlacement.NotStarted.self) { try await service.fork(request, creationID: request.requestID) }
                fixture.rejectPlacement = false
                let pane = try await service.fork(request, creationID: request.requestID)
                #expect(pane == "%99" && fixture.launches.count == 1)
            }
        }
    }

    @Test("Antigravity preparation fails closed when cross-Agent handoff service is not ready yet")
    func antigravityPrepareFailsClosedWithoutHandoffService() async throws {
        let agy = try #require(AgentForkSource(pane: PaneState(
            paneId: "%9",
            sessionName: "work",
            tmuxWindowId: "@9",
            currentPath: "/repo",
            agentSession: .init(paneId: "%9", pluginID: "antigravity"),
            claudeSessionID: UUID().uuidString
        )))
        let service = AgentForkService(
            source: { _ in agy },
            core: { _ in nil },
            refresh: { },
            launch: { _, _, _, _, _, _ in "%0" },
            prepareHandoff: { _, _ in nil }
        )
        await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].inspect = { _ in throw AgentForkError("not a git repo") }
        } operation: {
            await #expect(throws: AgentForkError.self) {
                _ = try await service.prepare(agy)
            }
        }
    }

    @Test("D03/D05 & Supplemental Decision 2: prepare validates without copying, pre-copy errors stay retryable, post-copy launch failure preserves session & reports recovery, outcome-unknown locks requestID")
    func crossSubscriptionSideEffectLifecycleAndRecoveryReporting() async throws {
        actor CrossSubMockCore: AgentSourceSessionForking, AgentProviderForking {
            var validateCalls = 0
            var copyCalls = 0
            var copiedProjectPaths: [String] = []
            var failValidate = false
            var failMode: String?
            var createdSessionID = UUID().uuidString.lowercased()

            func setFailValidate(_ value: Bool) { failValidate = value }
            func setFailMode(_ value: String?) { failMode = value }

            func forkHasSideEffects(for targetProviderID: String?, inheriting: Bool) async -> Bool {
                !inheriting && (targetProviderID == "openai" || targetProviderID?.hasPrefix("openai:") == true)
            }

            func validateFork(
                sessionID _: String,
                projectPath _: String,
                locatingWith _: AgentResumeInvocation?,
                inheriting _: Bool,
                targetProviderID _: String?,
                modelOptions _: AgentForkModelOptions?
            ) async throws {
                validateCalls += 1
                if failValidate {
                    throw AgentForkError("Preflight validation failed before copy")
                }
            }

            func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch {
                try await commandForFork(sessionID: sessionID, projectPath: projectPath, targetProviderID: nil, locatingWith: nil, modelOptions: nil)
            }

            func commandForFork(sessionID: String, projectPath: String, locatingWith invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
                try await commandForFork(sessionID: sessionID, projectPath: projectPath, targetProviderID: nil, locatingWith: invocation, modelOptions: nil)
            }

            func commandForFork(sessionID: String, projectPath: String, targetProviderID: String?) async throws -> AgentForkLaunch {
                try await commandForFork(sessionID: sessionID, projectPath: projectPath, targetProviderID: targetProviderID, locatingWith: nil, modelOptions: nil)
            }

            func commandForFork(
                sessionID _: String,
                projectPath: String,
                targetProviderID: String?,
                locatingWith _: AgentResumeInvocation?,
                modelOptions _: AgentForkModelOptions?
            ) async throws -> AgentForkLaunch {
                if failMode == "preflight" {
                    throw AgentForkPreflightError(AgentForkError("Target rejected inherited model; customize Model / Reasoning Effort and retry."))
                }
                copyCalls += 1
                copiedProjectPaths.append(projectPath)
                if failMode == "outcome_unknown" {
                    throw AgentForkError("RPC timed out after dispatching thread/fork; will not duplicate.")
                }
                return AgentForkLaunch(
                    command: LaunchCommand(command: "codex", args: ["resume", createdSessionID, "-C", projectPath], env: ["CODEX_HOME": "/target/c2"]),
                    createdSession: .init(
                        pluginID: "codex",
                        targetAccountLabel: targetProviderID == "openai:c2" ? "OpenAI · Personal" : "OpenAI (Default)",
                        targetConfigRoot: "/target/c2",
                        targetUsesDefaultRoot: false,
                        sessionID: createdSessionID,
                        projectPath: projectPath,
                        recoveryCommand: "CODEX_HOME='/target/c2' codex resume \(createdSessionID) -C '\(projectPath)'"
                    )
                )
            }

            func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
            func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
            func handleIngress(_: IngressFrame) async -> PluginEvent? { nil }
            func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
            func refreshProjects() async { }
            func install(configRoot _: String?) async throws -> InstallResult { .alreadyInstalled }
            func uninstall(configRoot _: String?) async throws { }
            func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "1") }
            func applySettings(_: Data) async -> SettingsResult { .applied }
            func shutdown() async { }
        }

        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%7",
            sessionName: "work",
            tmuxWindowId: "@7",
            currentPath: "/repo",
            agentSession: .init(paneId: "%7", pluginID: "codex"),
            claudeSessionID: UUID().uuidString.lowercased()
        )))
        let mockCore = CrossSubMockCore()
        let failLaunch = LockIsolated(false)
        let worktreeCreated = LockIsolated(0)
        let invocation = AgentResumeInvocation(
            executable: "codex",
            arguments: [],
            configurationRoots: ["CODEX_HOME": "/source/c1"],
            providerID: "openai:c1",
            modelSelection: .init(model: "gpt-5.4", effort: "high")
        )
        let service = AgentForkService(
            source: { _ in source },
            core: { _ in mockCore },
            refresh: { },
            sourceSettings: { _ in
                .init(providerID: "openai:c1", modelSelection: .init(model: "gpt-5.4", effort: "high"), modelSource: .live)
            },
            sourceInvocation: { _ in invocation },
            launch: { _, _, _, _, _, _ in
                if failLaunch.value {
                    throw AgentForkError("tmux new-window failed")
                }
                return "%88"
            }
        )

        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].inspect = { _ in
                AgentForkWorktree(repositoryRoot: "/repo", primaryRoot: "/repo", head: "deadbeef", relativeDirectory: "", hasUncommittedChanges: false)
            }
            $0[AgentForkWorktreeClient.self].create = { _, _ in
                worktreeCreated.withValue { $0 += 1 }
                return "/repo/.worktrees/wt1"
            }
        } operation: {
            // 1. D05: prepare() invokes validateFork even when sourceSettings != nil, with ZERO copies.
            _ = try await service.prepare(source)
            #expect(await mockCore.validateCalls == 1)
            #expect(await mockCore.copyCalls == 0)

            // 2. D05: Failed validateFork stops BEFORE creating a git worktree.
            await mockCore.setFailValidate(true)
            await #expect(throws: AgentForkError.self) {
                _ = try await service.fork(.init(
                    source: source,
                    worktree: .init(name: "wt1", expectedHead: "deadbeef"),
                    targetProviderID: "openai:c2",
                    modelPolicy: .inheritSource
                ))
            }
            #expect(worktreeCreated.value == 0)
            #expect(await mockCore.copyCalls == 0)
            await mockCore.setFailValidate(false)

            // 3. Supplemental Decision 2: Post-copy tmux launch failure preserves session, reports target account + ID + recovery,
            //    and retrying the same requestID NEVER triggers a duplicate copy!
            failLaunch.setValue(true)
            let launchFailReq = ForkAgentSession(
                source: source,
                targetProviderID: "openai:c2",
                modelPolicy: .inheritSource
            )
            let expectedID = await mockCore.createdSessionID
            do {
                _ = try await service.fork(launchFailReq)
                Issue.record("Expected post-copy launch error")
            } catch {
                #expect(error.localizedDescription.contains("OpenAI · Personal"))
                #expect(error.localizedDescription.contains(expectedID))
                #expect(error.localizedDescription.contains("CODEX_HOME='/target/c2' codex resume \(expectedID)"))
            }
            #expect(await mockCore.copyCalls == 1)
            failLaunch.setValue(false)
            // Retrying same requestID replays cached error instead of duplicating target session!
            await #expect(throws: AgentForkError.self) {
                _ = try await service.fork(launchFailReq)
            }
            #expect(await mockCore.copyCalls == 1)

            // 4. D07 / Supplemental Decision 2: outcome_unknown locks requestID so retry never duplicates thread/fork.
            await mockCore.setFailMode("outcome_unknown")
            let unknownReq = ForkAgentSession(
                source: source,
                targetProviderID: "openai:c2",
                modelPolicy: .targetDefault
            )
            await #expect(throws: AgentForkError.self) { _ = try await service.fork(unknownReq) }
            await mockCore.setFailMode(nil)
            await #expect(throws: AgentForkError.self) { _ = try await service.fork(unknownReq) }
            #expect(await mockCore.copyCalls == 2) // incremented once for unknownReq, NOT twice on retry!

            // 5. D01: AgentCLIService parses independent provider + model_policy + model + effort into ForkAgentSession.
            let capturedFork = LockIsolated<ForkAgentSession?>(nil)
            let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let paneWithWorkspace = try #require(AgentForkSource(pane: PaneState(
                paneId: "%7",
                sessionName: "work",
                tmuxWindowId: "@7",
                currentPath: "/repo",
                agentSession: .init(paneId: "%7", pluginID: "codex"),
                claudeSessionID: source.sessionID,
                workspaceIdentity: workspace
            )))
            let proc = PluginIngressPeer.Process(processID: 1234, parentProcessID: 1, userID: 501, startSeconds: 1, startMicroseconds: 1)
            let instance = AgentWorkflowInstance(
                hostID: UUID(),
                pluginID: "codex",
                processID: 1234,
                processRuntimeID: proc.runtimeID,
                workspacePane: workspace,
                paneID: "%7",
                conversationID: source.sessionID,
                displayName: "work",
                workingDirectory: "/repo",
                capabilities: nil,
                readiness: .ready
            )
            let cliService = AgentCLIService(
                instances: { [instance] },
                source: { _ in paneWithWorkspace },
                prepare: { _ in AgentForkPreparation(source: paneWithWorkspace, worktree: nil) },
                fork: { req in
                    capturedFork.setValue(req)
                    return "%99"
                }
            )
            let peer = try #require(PluginIngressPeer.capture(peerPID: 1234, userID: 501) { pid in pid == 1234 ? proc : nil })
            let reqID = UUID().uuidString
            let rpcReply = await cliService.handle(
                JSONRPCRequest(
                    id: "cli-1",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(reqID),
                        "conversation_id": .string(source.sessionID),
                        "provider": .string("openai:c2"),
                        "model_policy": .string("target_default"),
                    ]
                ),
                peer: peer
            )
            #expect(rpcReply.error == nil)
            #expect(capturedFork.value?.targetProviderID == "openai:c2")
            #expect(capturedFork.value?.modelPolicy == .targetDefault)
            #expect(capturedFork.value?.inheritsSourceConfiguration == false)

            // Effort-only RPC defaults to inheritSource + customEffort.
            let rpcEffortReply = await cliService.handle(
                JSONRPCRequest(
                    id: "cli-2",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(UUID().uuidString),
                        "conversation_id": .string(source.sessionID),
                        "provider": .string("openai:c2"),
                        "effort": .string("xhigh"),
                    ]
                ),
                peer: peer
            )
            #expect(rpcEffortReply.error == nil)
            #expect(capturedFork.value?.modelPolicy == .inheritSource)
            #expect(capturedFork.value?.modelSelection == nil)
            #expect(capturedFork.value?.customEffort == "xhigh")

            // 6. R05: CLI `default_configuration` and `provider` map modelPolicy only for Codex/Claude,
            //    keeping Traex / Antigravity / Pi / OpenCode untouched (`modelPolicy == nil`).
            let rpcDefaultFlagReply = await cliService.handle(
                JSONRPCRequest(
                    id: "cli-3",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(UUID().uuidString),
                        "conversation_id": .string(source.sessionID),
                        "provider": .string("openai:c2"),
                        "default_configuration": .bool(true),
                    ]
                ),
                peer: peer
            )
            #expect(rpcDefaultFlagReply.error == nil)
            #expect(capturedFork.value?.modelPolicy == .targetDefault)
            #expect(capturedFork.value?.targetProviderID == "openai:c2")

            // Codex official subscription `--provider openai:c2` alone defaults to `.inheritSource`,
            // while custom API `--provider openrouter` alone leaves `modelPolicy == nil`.
            _ = await cliService.handle(
                JSONRPCRequest(
                    id: "cli-4",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(UUID().uuidString),
                        "conversation_id": .string(source.sessionID),
                        "provider": .string("openai:c2"),
                    ]
                ),
                peer: peer
            )
            #expect(capturedFork.value?.modelPolicy == .inheritSource)
            _ = await cliService.handle(
                JSONRPCRequest(
                    id: "cli-5",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(UUID().uuidString),
                        "conversation_id": .string(source.sessionID),
                        "provider": .string("openrouter"),
                    ]
                ),
                peer: peer
            )
            #expect(capturedFork.value?.modelPolicy == nil)
            #expect(capturedFork.value?.targetProviderID == "openrouter")

            for otherPlugin in ["traex", "antigravity", "pi", "opencode"] {
                let otherSessionID = otherPlugin == "opencode" ? "ses_test123456" : source.sessionID
                let otherPane = try #require(AgentForkSource(pane: PaneState(
                    paneId: "%8",
                    sessionName: "work",
                    tmuxWindowId: "@8",
                    currentPath: "/repo",
                    agentSession: .init(paneId: "%8", pluginID: otherPlugin),
                    claudeSessionID: otherSessionID,
                    workspaceIdentity: workspace
                )))
                let otherInstance = AgentWorkflowInstance(
                    hostID: UUID(),
                    pluginID: otherPlugin,
                    processID: 1234,
                    processRuntimeID: proc.runtimeID,
                    workspacePane: workspace,
                    paneID: "%8",
                    conversationID: otherSessionID,
                    displayName: "work",
                    workingDirectory: "/repo",
                    capabilities: nil,
                    readiness: .ready
                )
                let otherCaptured = LockIsolated<ForkAgentSession?>(nil)
                let otherCLI = AgentCLIService(
                    instances: { [otherInstance] },
                    source: { _ in otherPane },
                    prepare: { _ in AgentForkPreparation(source: otherPane, worktree: nil) },
                    fork: { req in
                        otherCaptured.setValue(req)
                        return "%100"
                    }
                )
                let reply = await otherCLI.handle(
                    JSONRPCRequest(
                        id: "other-\(otherPlugin)",
                        method: "agent.fork",
                        params: [
                            "request_id": .string(UUID().uuidString),
                            "conversation_id": .string(otherSessionID),
                            "provider": .string("custom"),
                            "default_configuration": .bool(true),
                        ]
                    ),
                    peer: peer
                )
                #expect(reply.error == nil)
                let expectedPolicy: AgentForkModelPolicy? = otherPlugin == "antigravity" ? .targetDefault : nil
                #expect(otherCaptured.value?.modelPolicy == expectedPolicy)
                #expect(otherCaptured.value?.targetProviderID == "custom")
                #expect(otherCaptured.value?.inheritsSourceConfiguration == false)
            }

            // 7. R01: Wired sourceInvocation identity-verification failure MUST abort before worktree & copy.
            let unverifiedService = AgentForkService(
                source: { _ in source },
                core: { _ in mockCore },
                refresh: { },
                sourceSettings: { _ in .init(providerID: "openai:c1", modelSelection: nil) },
                sourceInvocation: { _ in
                    throw AgentRestartError("Could not verify the active conversation. Wait for the Agent to finish starting or switching conversations, then try again.")
                },
                providerModelOptions: { _ in
                    ["deepseek": [.init(id: "deepseek-chat", name: "deepseek-chat", efforts: ["low", "high"], defaultEffort: "high")]]
                },
                launch: { _, _, _, _, _, _ in "%99" }
            )
            let copiesBeforeUnverified = await mockCore.copyCalls
            let worktreesBeforeUnverified = worktreeCreated.value
            await #expect(throws: Error.self) {
                _ = try await unverifiedService.fork(ForkAgentSession(
                    source: source,
                    worktree: .init(name: "unverified-wt", expectedHead: "deadbeef"),
                    targetProviderID: "openai:c2",
                    modelPolicy: .targetDefault
                ))
            }
            #expect(await mockCore.copyCalls == copiesBeforeUnverified)
            #expect(worktreeCreated.value == worktreesBeforeUnverified)

            // 8. R10: prepare() forwards static custom Provider model options into AgentForkPreparation.
            let catalogService = AgentForkService(
                source: { _ in source },
                core: { _ in mockCore },
                refresh: { },
                sourceSettings: { _ in .init(providerID: "openai:c1", modelSelection: nil) },
                sourceInvocation: { _ in invocation },
                providerModelOptions: { _ in
                    ["deepseek": [.init(id: "deepseek-chat", name: "deepseek-chat", efforts: ["low", "high"], defaultEffort: "high")]]
                },
                launch: { _, _, _, _, _, _ in "%99" }
            )
            let preparedWithCatalog = try await catalogService.prepare(source)
            #expect(preparedWithCatalog.providerModelOptions?["deepseek"]?.map(\.id) == ["deepseek-chat"])

            // 9. R03 + R15: AgentCLIService preserves source Provider on model/effort-only Fork,
            //    handles explicit same-type `--target-agent codex` as native Fork, and rejects
            //    cross-Agent `--target-agent claude-code` with model/effort overrides.
            let cliWithSourceProvider = AgentCLIService(
                instances: { [instance] },
                source: { _ in paneWithWorkspace },
                prepare: { _ in AgentForkPreparation(source: paneWithWorkspace, worktree: nil) },
                sourceProviderID: { _ in "openrouter" },
                fork: { req in
                    capturedFork.setValue(req)
                    return "%99"
                }
            )
            // 9a. R03: `--model` without `--provider` resolves `openrouter` upfront.
            let modelOnlyCLI = await cliWithSourceProvider.handle(
                JSONRPCRequest(
                    id: "r03-model-only",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(UUID().uuidString),
                        "conversation_id": .string(source.sessionID),
                        "model_policy": .string("custom"),
                        "model": .string("openai/o3"),
                        "effort": .string("high"),
                        "inherit_configuration": .bool(false),
                    ]
                ),
                peer: peer
            )
            #expect(modelOnlyCLI.error == nil)
            #expect(capturedFork.value?.targetProviderID == "openrouter")
            #expect(capturedFork.value?.modelPolicy == .custom)
            #expect(capturedFork.value?.modelSelection == .init(model: "openai/o3", effort: "high"))

            // 9b. R03: `--default-configuration` without `--provider` leaves `targetProviderID == nil` (Current CLI config).
            let defaultOnlyCLI = await cliWithSourceProvider.handle(
                JSONRPCRequest(
                    id: "r03-default-only",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(UUID().uuidString),
                        "conversation_id": .string(source.sessionID),
                        "default_configuration": .bool(true),
                        "inherit_configuration": .bool(false),
                    ]
                ),
                peer: peer
            )
            #expect(defaultOnlyCLI.error == nil)
            #expect(capturedFork.value?.targetProviderID == nil)
            #expect(capturedFork.value?.modelPolicy == .targetDefault)

            // 9c. R15: Explicit same-type `--target-agent codex --provider openai:c2 --default-configuration`.
            let sameAgentDefault = await cliWithSourceProvider.handle(
                JSONRPCRequest(
                    id: "r15-same-default",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(UUID().uuidString),
                        "conversation_id": .string(source.sessionID),
                        "target_agent": .string("codex"),
                        "provider": .string("openai:c2"),
                        "default_configuration": .bool(true),
                        "inherit_configuration": .bool(false),
                    ]
                ),
                peer: peer
            )
            #expect(sameAgentDefault.error == nil)
            #expect(capturedFork.value?.isCrossAgentHandoff == false)
            #expect(capturedFork.value?.targetProviderID == "openai:c2")
            #expect(capturedFork.value?.modelPolicy == .targetDefault)

            // 9d. R15: Explicit same-type `--target-agent codex --model ...` succeeds as native Fork & preserves source Provider.
            let sameAgentModel = await cliWithSourceProvider.handle(
                JSONRPCRequest(
                    id: "r15-same-model",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(UUID().uuidString),
                        "conversation_id": .string(source.sessionID),
                        "target_agent": .string("codex"),
                        "model_policy": .string("custom"),
                        "model": .string("gpt-5.4"),
                        "inherit_configuration": .bool(false),
                    ]
                ),
                peer: peer
            )
            #expect(sameAgentModel.error == nil)
            #expect(capturedFork.value?.isCrossAgentHandoff == false)
            #expect(capturedFork.value?.targetProviderID == "openrouter")
            #expect(capturedFork.value?.modelPolicy == .custom)

            // 9e. R15: Explicit same-type `--target-agent codex` alone (omitted `inherit_configuration`) inherits source.
            let sameAgentBare = await cliWithSourceProvider.handle(
                JSONRPCRequest(
                    id: "r15-same-bare",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(UUID().uuidString),
                        "conversation_id": .string(source.sessionID),
                        "target_agent": .string("codex"),
                    ]
                ),
                peer: peer
            )
            #expect(sameAgentBare.error == nil)
            #expect(capturedFork.value?.isCrossAgentHandoff == false)
            #expect(capturedFork.value?.inheritsSourceConfiguration == true)

            // 9f. R15: Cross-Agent `--target-agent claude-code --model opus` is rejected by Host,
            //     while `--target-agent claude-code --default-configuration` stays a valid handoff.
            let crossAgentModel = await cliWithSourceProvider.handle(
                JSONRPCRequest(
                    id: "r15-cross-model",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(UUID().uuidString),
                        "conversation_id": .string(source.sessionID),
                        "target_agent": .string("claude-code"),
                        "model_policy": .string("custom"),
                        "model": .string("opus"),
                        "inherit_configuration": .bool(false),
                    ]
                ),
                peer: peer
            )
            #expect(crossAgentModel.error != nil)
            let crossAgentDefault = await cliWithSourceProvider.handle(
                JSONRPCRequest(
                    id: "r15-cross-default",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(UUID().uuidString),
                        "conversation_id": .string(source.sessionID),
                        "target_agent": .string("claude-code"),
                        "default_configuration": .bool(true),
                        "inherit_configuration": .bool(false),
                    ]
                ),
                peer: peer
            )
            #expect(crossAgentDefault.error == nil)
            #expect(capturedFork.value?.isCrossAgentHandoff == true)
            #expect(capturedFork.value?.modelPolicy == nil)
            #expect(capturedFork.value?.inheritsSourceConfiguration == false)

            // 10. R13: Source with official provider marker ("openai") in a manual config root
            //     + omitted `--provider` + `--model` + `--worktree`:
            //     worktree failure creates 0 copies; worktree success creates EXACTLY 1 copy with the final worktree path!
            let r13CopyPaths = LockIsolated<[String]>([])
            let r13FailWorktree = LockIsolated(true)
            let r13Core = CrossSubMockCore()
            let r13Service = AgentForkService(
                source: { _ in paneWithWorkspace },
                core: { _ in r13Core },
                refresh: { },
                sourceSettings: { _ in .init(providerID: "openai", modelSelection: .init(model: "gpt-5.4", effort: "high")) },
                sourceInvocation: { _ in
                    AgentResumeInvocation(
                        executable: "/usr/local/bin/codex",
                        arguments: [],
                        configurationRoots: ["CODEX_HOME": "/manual/additional-codex"],
                        providerID: "openai",
                        modelSelection: .init(model: "gpt-5.4", effort: "high")
                    )
                },
                launch: { _, _, prepared, _, _, _ in
                    if let dir = prepared.workingDirectory {
                        r13CopyPaths.withValue { $0.append(dir) }
                    }
                    return "%101"
                }
            )
            let r13CLI = AgentCLIService(
                instances: { [instance] },
                source: { _ in paneWithWorkspace },
                prepare: { src in try await r13Service.prepare(src) },
                sourceProviderID: { _ in "openai" },
                fork: { req in try await r13Service.fork(req) }
            )
            await withDependencies {
                $0[RoomDirectoryClient.self].resolve = { $0 }
                $0[AgentForkWorktreeClient.self].create = { _, wt in
                    if r13FailWorktree.value {
                        throw AgentForkError("git worktree add failed")
                    }
                    return "/repo/.worktrees/\(wt.name)"
                }
            } operation: {
                // 10a. Worktree creation failure -> 0 cross-account copies!
                let failReply = await r13CLI.handle(
                    JSONRPCRequest(
                        id: "r13-wt-fail",
                        method: "agent.fork",
                        params: [
                            "request_id": .string(UUID().uuidString),
                            "conversation_id": .string(source.sessionID),
                            "model_policy": .string("custom"),
                            "model": .string("o3"),
                            "worktree": .string("wt-fail"),
                            "expected_head": .string("deadbeef"),
                            "inherit_configuration": .bool(false),
                        ]
                    ),
                    peer: peer
                )
                #expect(failReply.error != nil)
                #expect(await r13Core.copyCalls == 0)

                // 10b. Worktree creation success -> exactly 1 copy using the final worktree directory!
                r13FailWorktree.setValue(false)
                let okReply = await r13CLI.handle(
                    JSONRPCRequest(
                        id: "r13-wt-ok",
                        method: "agent.fork",
                        params: [
                            "request_id": .string(UUID().uuidString),
                            "conversation_id": .string(source.sessionID),
                            "model_policy": .string("custom"),
                            "model": .string("o3"),
                            "worktree": .string("wt-ok"),
                            "expected_head": .string("deadbeef"),
                            "inherit_configuration": .bool(false),
                        ]
                    ),
                    peer: peer
                )
                #expect(okReply.error == nil)
                #expect(await r13Core.copyCalls == 1)
                #expect(await r13Core.copiedProjectPaths == ["/repo/.worktrees/wt-ok"])
                #expect(r13CopyPaths.value == ["/repo/.worktrees/wt-ok"])
            }
        }
    }

    @Test("R17: Custom Codex and Traex Providers perform zero config/catalog writes when Worktree fails and write once on success")
    func customCodexAndTraexProvidersAvoidPreWorktreeWrites() async throws {
            let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
                .appendingPathComponent("cx-r17-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let codexStateDir = root.appendingPathComponent("codex-state", isDirectory: true)
            let traexStateDir = root.appendingPathComponent("traex-state", isDirectory: true)
            try FileManager.default.createDirectory(at: codexStateDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: traexStateDir, withIntermediateDirectories: true)

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let cleanAPI = try registry.ensureCleanCodexAPIDirectory()
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            try vaultStore.upsert(VaultProviderMetadata(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer
            ))
            let fakeVault = root.appendingPathComponent("CtrlXVault")
            let helperURL = LockIsolated<URL?>(fakeVault)
            let openRouter = CodexProviderProfile(
                id: "openrouter",
                name: "OpenRouter",
                baseURL: "https://openrouter.ai/api/v1",
                model: "openai/gpt-4.1",
                environmentKey: "OPENROUTER_API_KEY",
                reasoningEffort: .medium,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let invalidCustom = CodexProviderProfile(
                id: "broken-custom",
                name: "Broken",
                baseURL: "not-a-valid-url",
                model: "openai/gpt-4.1",
                environmentKey: "BROKEN_API_KEY",
                reasoningEffort: .medium,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let queryURLCustom = CodexProviderProfile(
                id: "query-custom",
                name: "Query URL",
                baseURL: "https://openrouter.ai/api/v1?foo=bar",
                model: "openai/gpt-4.1",
                environmentKey: "QUERY_API_KEY",
                reasoningEffort: .medium,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let fragmentURLCustom = CodexProviderProfile(
                id: "fragment-custom",
                name: "Fragment URL",
                baseURL: "https://openrouter.ai/api/v1#section",
                model: "openai/gpt-4.1",
                environmentKey: "FRAGMENT_API_KEY",
                reasoningEffort: .medium,
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let traexCustom = CodexProviderProfile(
                id: "traex-custom",
                name: "Traex Custom",
                baseURL: "https://api.example.test/v1",
                model: "gpt-4.1",
                environmentKey: "TRAEX_CUSTOM_KEY",
                reasoningEffort: .medium
            )
            let codexSettingsData = try JSONEncoder().encode(CodexSettings(
                commandPath: "/opt/homebrew/bin/codex",
                autoRun: false,
                exportTelemetry: false,
                providers: [openRouter, invalidCustom, queryURLCustom, fragmentURLCustom]
            ))
            let traexSettingsData = try JSONEncoder().encode(CodexSettings(
                commandPath: "/opt/homebrew/bin/traex",
                autoRun: false,
                exportTelemetry: false,
                providers: [traexCustom]
            ))
            let bundledCatalog = #"{"models":[{"slug":"template-model","display_name":"Template","description":"Template","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"low","description":"Low"},{"effort":"medium","description":"Medium"},{"effort":"high","description":"High"}],"shell_type":"freeform","visibility":"hide","supported_in_api":false,"priority":99,"additional_speed_tiers":[],"service_tiers":[],"availability_nux":{"message":"New"},"upgrade":{"model":"newer","migration_markdown":"upgrade"},"model_messages":{"instructions_template":"i","approvals":"a"},"base_instructions":"i","include_skills_usage_instructions":true,"include_plugin_usage_instructions":true,"include_apps_usage_instructions":true,"support_verbosity":true,"default_verbosity":"high","apply_patch_tool_type":"freeform","web_search_tool_type":"text_and_image","truncation_policy":{"mode":"tokens","limit":10000},"supports_image_detail_original":true,"context_window":1000,"max_context_window":2000,"effective_context_window_percent":80,"experimental_supported_tools":[],"input_modalities":["text"],"supports_search_tool":true,"supports_experimental_context":true,"use_responses_lite":true,"supports_reasoning_effort_updates":true,"node_repl_auto_review_required":true,"node_repl_disabled":true,"model_specialty":"cyber","tool_mode":"code_mode_only","multi_agent_version":"v2","multi_agent_reasoning_effort":"high"}]}"#

            let syncCalls = LockIsolated(0)
            let catalogExportCalls = LockIsolated(0)
            let worktreeCalls = LockIsolated(0)
            let failWorktree = LockIsolated(true)
            let launchedDirs = LockIsolated<[String]>([])

            let countingRunner = ProcessRunner(
                run: { _, _, _, _ in ProcessResult(exitCode: 0, stdout: Data(), stderr: Data()) },
                runBounded: { _, args, _, _, _ in
                    if args.contains("models") {
                        catalogExportCalls.withValue { $0 += 1 }
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(bundledCatalog.utf8), stderr: Data())
                }
            )
            let sessionID = UUID().uuidString.lowercased()
            let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let codexSource = try #require(AgentForkSource(pane: PaneState(
                paneId: "%31",
                sessionName: "work",
                tmuxWindowId: "@31",
                currentPath: "/repo",
                agentSession: .init(paneId: "%31", pluginID: "codex"),
                claudeSessionID: sessionID,
                workspaceIdentity: workspace
            )))
            let traexSource = try #require(AgentForkSource(pane: PaneState(
                paneId: "%32",
                sessionName: "work",
                tmuxWindowId: "@32",
                currentPath: "/repo",
                agentSession: .init(paneId: "%32", pluginID: "traex"),
                claudeSessionID: sessionID,
                workspaceIdentity: workspace
            )))
            let proc = PluginIngressPeer.Process(processID: 2345, parentProcessID: 1, userID: 501, startSeconds: 1, startMicroseconds: 1)
            let peer = try #require(PluginIngressPeer.capture(peerPID: 2345, userID: 501) { pid in pid == 2345 ? proc : nil })
            let codexInstance = AgentWorkflowInstance(
                hostID: UUID(),
                pluginID: "codex",
                processID: 2345,
                processRuntimeID: proc.runtimeID,
                workspacePane: workspace,
                paneID: "%31",
                conversationID: sessionID,
                displayName: "work",
                workingDirectory: "/repo",
                capabilities: nil,
                readiness: .ready
            )

            struct NoopPluginHost: PluginHost {
                func emit(_: PluginEvent) async { }
                func emit(_: PluginEvent, origin _: PluginEventOrigin?) async { }
                func setProjects(_: [AgentProject]) async { }
                func sendText(sessionID _: String, _: String) async { }
                func sendKeys(sessionID _: String, _: [TmuxKey]) async { }
                func log(_: LogLine) async { }
                func agentPanesIfAvailable() async -> [String]? { nil }
                func eventOrigin(paneID _: String) async -> PluginEventOrigin? { nil }
            }

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self].resolveBinaryURL = { helperURL.value }
                $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
                $0[ProcessRunner.self] = countingRunner
                $0[CodexProviderConfigurationClient.self].synchronize = { _, _, _ in
                    syncCalls.withValue { $0 += 1 }
                }
                $0[AgentForkHistoryClient.self].root = { _, _, _ in cleanAPI.path }
                $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: cleanAPI.path, filePath: "\(cleanAPI.path)/sessions/rollout-\(sessionID).jsonl") }
                $0[RoomDirectoryClient.self].resolve = { $0 }
                $0[AgentForkWorktreeClient.self].create = { _, wt in
                    worktreeCalls.withValue { $0 += 1 }
                    if failWorktree.value {
                        throw AgentForkError("branch already exists or HEAD changed")
                    }
                    return "/repo/.worktrees/\(wt.name)"
                }
                $0[SecretsService.self] = .inMemory()
                $0[SecretsService.self].loadSecret = { _ in "sk-traex-test" }
            } operation: {
                let codexCore = CodexPluginCore(distribution: .codex)
                try await codexCore.initialize(
                    PluginEnv(pluginRoot: root, stateDir: codexStateDir, appVersion: "1.0.0", settings: codexSettingsData, marketplaceSource: root),
                    host: NoopPluginHost()
                )
                let traexCore = CodexPluginCore(distribution: .traex)
                try await traexCore.initialize(
                    PluginEnv(pluginRoot: root, stateDir: traexStateDir, appVersion: "1.0.0", settings: traexSettingsData, marketplaceSource: root),
                    host: NoopPluginHost()
                )
                // Reset startup synchronize calls; measure strictly the Fork lifecycle.
                syncCalls.setValue(0)
                catalogExportCalls.setValue(0)

                #expect(await codexCore.forkHasSideEffects(for: "openrouter", inheriting: false) == true)
                #expect(await codexCore.forkHasSideEffects(for: "openrouter", inheriting: true) == false)
                #expect(await codexCore.forkHasSideEffects(for: nil, inheriting: false) == false)
                #expect(await traexCore.forkHasSideEffects(for: "traex-custom", inheriting: false) == true)
                #expect(await traexCore.forkHasSideEffects(for: "traex-custom", inheriting: true) == false)
                #expect(await traexCore.forkHasSideEffects(for: "openai", inheriting: false) == false)

                let codexSourceInvocation = AgentResumeInvocation(
                    executable: "/opt/homebrew/bin/codex",
                    arguments: [],
                    configurationRoots: ["CODEX_HOME": cleanAPI.path],
                    providerID: "openrouter",
                    modelSelection: .init(model: "openai/gpt-4.1", effort: "medium")
                )
                let traexSourceInvocation = AgentResumeInvocation(
                    executable: "/opt/homebrew/bin/traex",
                    arguments: [],
                    configurationRoots: ["TRAEX_HOME": cleanAPI.path],
                    providerID: "traex-custom",
                    modelSelection: .init(model: "gpt-4.1", effort: "medium")
                )
                let forkService = AgentForkService(
                    source: { paneID in paneID == "%32" ? traexSource : codexSource },
                    core: { pluginID in pluginID == "traex" ? traexCore : codexCore },
                    refresh: { },
                    inherit: { src, projectPath in
                        if src.pluginID == "traex" {
                            return try await traexCore.commandForFork(
                                sessionID: src.sessionID,
                                projectPath: projectPath,
                                inheriting: traexSourceInvocation
                            )
                        }
                        return try await codexCore.commandForFork(
                            sessionID: src.sessionID,
                            projectPath: projectPath,
                            inheriting: codexSourceInvocation
                        )
                    },
                    sourceSettings: { src in
                        .init(
                            providerID: src.pluginID == "traex" ? "traex-custom" : "openrouter",
                            modelSelection: .init(model: "openai/gpt-4.1", effort: "medium")
                        )
                    },
                    sourceInvocation: { src in
                        src.pluginID == "traex" ? traexSourceInvocation : codexSourceInvocation
                    },
                    launch: { _, _, prepared, _, _, _ in
                        if let dir = prepared.workingDirectory {
                            launchedDirs.withValue { $0.append(dir) }
                        }
                        return "%200"
                    }
                )
                let cli = AgentCLIService(
                    instances: { [codexInstance] },
                    source: { _ in codexSource },
                    prepare: { src in try await forkService.prepare(src) },
                    sourceProviderID: { _ in "openrouter" },
                    fork: { req in try await forkService.fork(req) }
                )

                // 1. Codex custom Provider + --model + --worktree when Worktree fails:
                //    0 config/batchWrite synchronize calls and 0 model_catalog_json writes!
                let failedCodexWT = await cli.handle(
                    JSONRPCRequest(
                        id: "r17-codex-fail",
                        method: "agent.fork",
                        params: [
                            "request_id": .string(UUID().uuidString),
                            "conversation_id": .string(sessionID),
                            "model_policy": .string("custom"),
                            "model": .string("openai/o3"),
                            "worktree": .string("wt-fail"),
                            "expected_head": .string("deadbeef"),
                            "inherit_configuration": .bool(false),
                        ]
                    ),
                    peer: peer
                )
                #expect(failedCodexWT.error != nil)
                #expect(syncCalls.value == 0)
                #expect(catalogExportCalls.value == 0)
                #expect((try FileManager.default.contentsOfDirectory(atPath: codexStateDir.path)).isEmpty)

                // 2. Invalid custom Provider fails read-only preflight BEFORE touching git worktree or disk.
                let worktreesBeforeInvalid = worktreeCalls.value
                await #expect(throws: Error.self) {
                    _ = try await forkService.fork(ForkAgentSession(
                        source: codexSource,
                        worktree: .init(name: "wt-invalid", expectedHead: "deadbeef"),
                        targetProviderID: "broken-custom"
                    ))
                }
                #expect(worktreeCalls.value == worktreesBeforeInvalid)
                #expect(syncCalls.value == 0)
                #expect(catalogExportCalls.value == 0)

                // 3. Codex custom Provider + --model + --worktree when Worktree succeeds:
                //    EXACTLY 1 config/batchWrite synchronize call and EXACTLY 1 catalog write!
                failWorktree.setValue(false)
                let okCodexWT = await cli.handle(
                    JSONRPCRequest(
                        id: "r17-codex-ok",
                        method: "agent.fork",
                        params: [
                            "request_id": .string(UUID().uuidString),
                            "conversation_id": .string(sessionID),
                            "model_policy": .string("custom"),
                            "model": .string("openai/o3"),
                            "worktree": .string("wt-ok"),
                            "expected_head": .string("deadbeef"),
                            "inherit_configuration": .bool(false),
                        ]
                    ),
                    peer: peer
                )
                #expect(okCodexWT.error == nil)
                #expect(syncCalls.value == 1)
                #expect(catalogExportCalls.value == 1)
                #expect(launchedDirs.value == ["/repo/.worktrees/wt-ok"])
                #expect(!(try FileManager.default.contentsOfDirectory(atPath: codexStateDir.path)).isEmpty)

                // 4. Sibling path: Traex custom Provider + --worktree performs 0 catalog writes on fail and 1 on success!
                syncCalls.setValue(0)
                catalogExportCalls.setValue(0)
                failWorktree.setValue(true)
                await #expect(throws: Error.self) {
                    _ = try await forkService.fork(ForkAgentSession(
                        source: traexSource,
                        worktree: .init(name: "traex-fail", expectedHead: "deadbeef"),
                        targetProviderID: "traex-custom"
                    ))
                }
                #expect(catalogExportCalls.value == 0)
                #expect((try FileManager.default.contentsOfDirectory(atPath: traexStateDir.path)).isEmpty)

                failWorktree.setValue(false)
                _ = try await forkService.fork(ForkAgentSession(
                    source: traexSource,
                    worktree: .init(name: "traex-ok", expectedHead: "deadbeef"),
                    targetProviderID: "traex-custom"
                ))
                #expect(catalogExportCalls.value == 1)
                #expect(!(try FileManager.default.contentsOfDirectory(atPath: traexStateDir.path)).isEmpty)

                // 5. R17 (inherited Worktree path): Inheriting source custom API Provider + Worktree
                //    performs 0 synchronize/catalog writes on worktree failure, and EXACTLY 1 on success!
                for file in try FileManager.default.contentsOfDirectory(at: codexStateDir, includingPropertiesForKeys: nil) {
                    try FileManager.default.removeItem(at: file)
                }
                for file in try FileManager.default.contentsOfDirectory(at: traexStateDir, includingPropertiesForKeys: nil) {
                    try FileManager.default.removeItem(at: file)
                }
                syncCalls.setValue(0)
                catalogExportCalls.setValue(0)
                failWorktree.setValue(true)
                await #expect(throws: Error.self) {
                    _ = try await forkService.fork(ForkAgentSession(
                        source: codexSource,
                        worktree: .init(name: "inherit-codex-fail", expectedHead: "deadbeef"),
                        inheritsSourceConfiguration: true
                    ))
                }
                #expect(syncCalls.value == 0)
                #expect(catalogExportCalls.value == 0)
                #expect((try FileManager.default.contentsOfDirectory(atPath: codexStateDir.path)).isEmpty)

                failWorktree.setValue(false)
                launchedDirs.setValue([])
                _ = try await forkService.fork(ForkAgentSession(
                    source: codexSource,
                    worktree: .init(name: "inherit-codex-ok", expectedHead: "deadbeef"),
                    inheritsSourceConfiguration: true
                ))
                #expect(syncCalls.value == 1)
                #expect(catalogExportCalls.value == 1)
                #expect(launchedDirs.value == ["/repo/.worktrees/inherit-codex-ok"])

                // Traex inherited custom Provider + Worktree: 0 writes on fail, 1 write on success.
                catalogExportCalls.setValue(0)
                failWorktree.setValue(true)
                await #expect(throws: Error.self) {
                    _ = try await forkService.fork(ForkAgentSession(
                        source: traexSource,
                        worktree: .init(name: "inherit-traex-fail", expectedHead: "deadbeef"),
                        inheritsSourceConfiguration: true
                    ))
                }
                #expect(catalogExportCalls.value == 0)
                #expect((try FileManager.default.contentsOfDirectory(atPath: traexStateDir.path)).isEmpty)

                failWorktree.setValue(false)
                _ = try await forkService.fork(ForkAgentSession(
                    source: traexSource,
                    worktree: .init(name: "inherit-traex-ok", expectedHead: "deadbeef"),
                    inheritsSourceConfiguration: true
                ))
                #expect(catalogExportCalls.value == 1)

                // 6. R19: Strict Vault URL normalization (query / fragment) and missing Vault Helper
                //    fail read-only preflight BEFORE git worktree creation (`worktreeCalls` unchanged,
                //    `syncCalls == 0`, `catalogExportCalls == 0`, zero Keychain/Touch ID reads).
                syncCalls.setValue(0)
                catalogExportCalls.setValue(0)
                let worktreesBeforeR19 = worktreeCalls.value
                for badVaultProviderID in ["query-custom", "fragment-custom"] {
                    await #expect(throws: Error.self) {
                        _ = try await forkService.fork(ForkAgentSession(
                            source: codexSource,
                            worktree: .init(name: "wt-\(badVaultProviderID)", expectedHead: "deadbeef"),
                            targetProviderID: badVaultProviderID
                        ))
                    }
                }
                #expect(worktreeCalls.value == worktreesBeforeR19)
                #expect(syncCalls.value == 0)
                #expect(catalogExportCalls.value == 0)

                // Missing Vault Helper fails preflight for BOTH explicit and inherited Worktree Fork.
                helperURL.setValue(nil)
                await #expect(throws: Error.self) {
                    _ = try await forkService.fork(ForkAgentSession(
                        source: codexSource,
                        worktree: .init(name: "wt-no-helper-explicit", expectedHead: "deadbeef"),
                        targetProviderID: "openrouter"
                    ))
                }
                await #expect(throws: Error.self) {
                    _ = try await forkService.fork(ForkAgentSession(
                        source: codexSource,
                        worktree: .init(name: "wt-no-helper-inherit", expectedHead: "deadbeef"),
                        inheritsSourceConfiguration: true
                    ))
                }
                #expect(worktreeCalls.value == worktreesBeforeR19)
                #expect(syncCalls.value == 0)
                #expect(catalogExportCalls.value == 0)
            }
    }

    @Test("D09: AgentForkService and AgentCLIService preserve structured VaultError codes and recovery info")
    func forkPreservesStructuredVaultErrorCodes() async throws {
        let workspace = WorkspacePaneIdentity(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%51",
            sessionName: "work",
            tmuxWindowId: "@51",
            currentPath: "/repo",
            agentSession: .init(paneId: "%51", pluginID: "antigravity"),
            claudeSessionID: "11111111-1111-4111-8111-111111111111",
            workspaceIdentity: workspace
        )))
        let proc = PluginIngressPeer.Process(processID: 4242, parentProcessID: 1, userID: 501, startSeconds: 1, startMicroseconds: 1)
        let instance = AgentWorkflowInstance(
            hostID: UUID(),
            pluginID: "antigravity",
            processID: 4242,
            processRuntimeID: proc.runtimeID,
            workspacePane: workspace,
            paneID: "%51",
            conversationID: source.sessionID,
            displayName: "agy",
            workingDirectory: "/repo",
            capabilities: nil,
            readiness: .ready
        )
        let peer = try #require(PluginIngressPeer.capture(peerPID: 4242, userID: 501) { pid in pid == 4242 ? proc : nil })
        let testCore = ForkTestCore(forkHasSideEffects: true)

        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
        } operation: {
            let forkService = AgentForkService(
                source: { _ in source },
                core: { _ in testCore },
                refresh: { },
                inherit: { _, _ in throw VaultError.touchIDRequired("Unlock Touch ID on this Mac to start this Vault API session.") },
                sourceSettings: { _ in .init(providerID: "gw", modelSelection: nil) },
                sourceInvocation: { _ in .init(executable: "/fixture/agy", arguments: [], providerID: "gw") },
                launch: { _, _, _, _, _, _ in "%99" }
            )
            let cli = AgentCLIService(
                instances: { [instance] },
                source: { _ in source },
                prepare: { _ in .init(source: source, worktree: nil) },
                sourceProviderID: { _ in "gw" },
                fork: { req in try await forkService.fork(req) }
            )
            let resp = await cli.handle(
                JSONRPCRequest(
                    id: "d09-vault",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(UUID().uuidString),
                        "conversation_id": .string(source.sessionID),
                        "inherit_configuration": .bool(true),
                    ]
                ),
                peer: peer
            )
            #expect(resp.error?.code == "vault_touch_id_required")
            #expect(resp.error?.message.contains("Touch ID") == true)

            // R11: VaultWrappedError thrown post-ACP preserves BOTH structured Vault error code AND recovery message.
            let postCopyForkService = AgentForkService(
                source: { _ in source },
                core: { _ in testCore },
                refresh: { },
                inherit: { _, _ in
                    throw VaultWrappedError(
                        vaultError: .unavailable(.helperNotFound),
                        descriptionText: "CtrlXVault helper missing.\nThe forked session was already created (session ID: 22222222-2222-4222-8222-222222222222)."
                    )
                },
                sourceSettings: { _ in .init(providerID: "gw", modelSelection: nil) },
                sourceInvocation: { _ in .init(executable: "/fixture/agy", arguments: [], providerID: "gw") },
                launch: { _, _, _, _, _, _ in "%99" }
            )
            let postCopyCLI = AgentCLIService(
                instances: { [instance] },
                source: { _ in source },
                prepare: { _ in .init(source: source, worktree: nil) },
                sourceProviderID: { _ in "gw" },
                fork: { req in try await postCopyForkService.fork(req) }
            )
            let postCopyResp = await postCopyCLI.handle(
                JSONRPCRequest(
                    id: "r11-wrapped-vault",
                    method: "agent.fork",
                    params: [
                        "request_id": .string(UUID().uuidString),
                        "conversation_id": .string(source.sessionID),
                        "inherit_configuration": .bool(true),
                    ]
                ),
                peer: peer
            )
            #expect(postCopyResp.error?.code == "vault_unavailable")
            #expect(postCopyResp.error?.message.contains("22222222-2222-4222-8222-222222222222") == true)
        }
    }

    @Test("R03: Codex paginated cross-account Fork rejects symlinked target date directory before Worktree creation")
    func paginatedTargetDateDirectoryEscapeStopsBeforeWorktree() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r03-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = AccountRegistry(homeDirectory: root.appendingPathComponent("h", isDirectory: true))
        let srcAccount = try registry.allocateAccount(pluginID: "codex", alias: "Src")
        try registry.registerAccount(srcAccount)
        let dstAccount = try registry.allocateAccount(pluginID: "codex", alias: "Dst")
        try registry.registerAccount(dstAccount)

        let sessionID = "01a29d8c-0000-70f0-a00e-1234567890ab"
        let srcDayDir = URL(fileURLWithPath: srcAccount.path, isDirectory: true)
            .appendingPathComponent("sessions/2026/12/25", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDayDir, withIntermediateDirectories: true)
        let rolloutURL = srcDayDir.appendingPathComponent("rollout-2026-12-25T10-00-00-\(sessionID).jsonl")
        let header = """
        {"ordinal":0,"timestamp":"2026-12-25T10:00:00.000Z","type":"session_meta","payload":{"id":"\(sessionID)","session_id":"\(sessionID)","history_mode":"paginated"}}
        """
        try Data((header + "\n").utf8).write(to: rolloutURL)

        let decoyOutside = root.appendingPathComponent("decoy-outside", isDirectory: true)
        try FileManager.default.createDirectory(at: decoyOutside, withIntermediateDirectories: true)
        let dstSessions = URL(fileURLWithPath: dstAccount.path, isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: dstSessions, withIntermediateDirectories: true)
        let currentYear = String(format: "%04d", Calendar.current.component(.year, from: Date()))
        try FileManager.default.createSymbolicLink(
            at: dstSessions.appendingPathComponent(currentYear),
            withDestinationURL: decoyOutside
        )

        let worktreeCalls = LockIsolated(0)
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%44",
            sessionName: "r03",
            tmuxWindowId: "@44",
            currentPath: "/repo",
            agentSession: .init(paneId: "%44", pluginID: "codex"),
            claudeSessionID: sessionID,
            workspaceIdentity: workspace
        )))
        let invocation = AgentResumeInvocation(
            executable: "/opt/homebrew/bin/codex",
            arguments: [],
            configurationRoots: ["CODEX_HOME": srcAccount.path],
            providerID: "openai:\(srcAccount.id)",
            modelSelection: .init(model: "gpt-5.4", effort: "high")
        )

        await withDependencies {
            $0[AccountRegistryClient.self] = .backed(by: registry)
            $0[AgentForkHistoryClient.self].root = { _, _, _ in srcAccount.path }
            $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: srcAccount.path, filePath: rolloutURL.path) }
            $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].create = { _, _ in
                worktreeCalls.withValue { $0 += 1 }
                return "/repo/.worktrees/wt-r03"
            }
        } operation: {
            let codexCore = CodexPluginCore(distribution: .codex)
            let forkService = AgentForkService(
                source: { _ in source },
                core: { _ in codexCore },
                refresh: { },
                inherit: { _, _ in Issue.record("Unexpected inherit call"); throw AgentForkError("unexpected") },
                sourceSettings: { _ in .init(providerID: "openai:\(srcAccount.id)", modelSelection: .init(model: "gpt-5.4", effort: "high")) },
                sourceInvocation: { _ in invocation },
                launch: { _, _, _, _, _, _ in "%201" }
            )

            await #expect(throws: Error.self) {
                _ = try await forkService.fork(ForkAgentSession(
                    source: source,
                    worktree: .init(name: "wt-r03", expectedHead: "deadbeef"),
                    targetProviderID: "openai:\(dstAccount.id)"
                ))
            }
            #expect(worktreeCalls.value == 0)
            #expect((try? FileManager.default.contentsOfDirectory(atPath: decoyOutside.path))?.isEmpty == true)
        }
    }

    @Test("R07: Non-paginated Codex cross-account Fork (>=512 KiB) rejects symlinked target date directory before Worktree creation")
    func nonPaginatedTargetDateDirectoryEscapeStopsBeforeWorktree() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r07-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = AccountRegistry(homeDirectory: root.appendingPathComponent("h", isDirectory: true))
        let srcAccount = try registry.allocateAccount(pluginID: "codex", alias: "Src")
        try registry.registerAccount(srcAccount)
        let dstAccount = try registry.allocateAccount(pluginID: "codex", alias: "Dst")
        try registry.registerAccount(dstAccount)

        let sessionID = "01a29d8c-0000-70f0-a00e-777777777777"
        let srcDayDir = URL(fileURLWithPath: srcAccount.path, isDirectory: true)
            .appendingPathComponent("sessions/2026/12/28", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDayDir, withIntermediateDirectories: true)
        let rolloutURL = srcDayDir.appendingPathComponent("rollout-2026-12-28T10-00-00-\(sessionID).jsonl")
        var data = Data("""
        {"timestamp":"2026-12-28T10:00:00.000Z","type":"session_meta","payload":{"id":"\(sessionID)","cwd":"/repo"}}
        """.utf8)
        data.append(0x0A)
        let pad = String(repeating: "a", count: 8_192)
        while data.count < 600_000 {
            data.append(Data("{\"timestamp\":\"2026-12-28T10:00:01.000Z\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"\(pad)\"}]}}\n".utf8))
        }
        try data.write(to: rolloutURL)

        let decoyOutside = root.appendingPathComponent("decoy-outside", isDirectory: true)
        try FileManager.default.createDirectory(at: decoyOutside, withIntermediateDirectories: true)
        let dstSessions = URL(fileURLWithPath: dstAccount.path, isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: dstSessions, withIntermediateDirectories: true)
        let currentYear = String(format: "%04d", Calendar.current.component(.year, from: Date()))
        try FileManager.default.createSymbolicLink(
            at: dstSessions.appendingPathComponent(currentYear),
            withDestinationURL: decoyOutside
        )

        let worktreeCalls = LockIsolated(0)
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%45",
            sessionName: "r07",
            tmuxWindowId: "@45",
            currentPath: "/repo",
            agentSession: .init(paneId: "%45", pluginID: "codex"),
            claudeSessionID: sessionID,
            workspaceIdentity: workspace
        )))
        let invocation = AgentResumeInvocation(
            executable: "/opt/homebrew/bin/codex",
            arguments: [],
            configurationRoots: ["CODEX_HOME": srcAccount.path],
            providerID: "openai:\(srcAccount.id)",
            modelSelection: .init(model: "gpt-5.4", effort: "high")
        )

        await withDependencies {
            $0[AccountRegistryClient.self] = .backed(by: registry)
            $0[AgentForkHistoryClient.self].root = { _, _, _ in srcAccount.path }
            $0[AgentForkHistoryClient.self].locate = { _, _, _ in .init(root: srcAccount.path, filePath: rolloutURL.path) }
            $0[AgentResumeExecutableClient.self].resolve = { _, fallback in fallback }
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].create = { _, _ in
                worktreeCalls.withValue { $0 += 1 }
                return "/repo/.worktrees/wt-r07"
            }
        } operation: {
            let codexCore = CodexPluginCore(distribution: .codex)
            let forkService = AgentForkService(
                source: { _ in source },
                core: { _ in codexCore },
                refresh: { },
                inherit: { _, _ in Issue.record("Unexpected inherit call"); throw AgentForkError("unexpected") },
                sourceSettings: { _ in .init(providerID: "openai:\(srcAccount.id)", modelSelection: .init(model: "gpt-5.4", effort: "high")) },
                sourceInvocation: { _ in invocation },
                launch: { _, _, _, _, _, _ in "%202" }
            )

            await #expect(throws: Error.self) {
                _ = try await forkService.fork(ForkAgentSession(
                    source: source,
                    worktree: .init(name: "wt-r07", expectedHead: "deadbeef"),
                    targetProviderID: "openai:\(dstAccount.id)"
                ))
            }
            #expect(worktreeCalls.value == 0)
            #expect((try? FileManager.default.contentsOfDirectory(atPath: decoyOutside.path))?.isEmpty == true)
        }
    }

    @Test("Prepare reuses a single sourceContext across preflight, defers Handoff export when includeHandoffPreview is false, and skips live models for targetDefault/custom Fork")
    func prepareDeduplicatesSourceContextDefersHandoffAndSkipsUnneededLiveModels() async throws {
        let sessionID = UUID().uuidString
        let workspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%88",
            sessionName: "perf",
            tmuxWindowId: "@8",
            currentPath: "/repo",
            agentSession: .init(paneId: "%88", pluginID: "codex"),
            claudeSessionID: sessionID,
            workspaceIdentity: workspace
        )))

        actor RecordingCore: AgentProviderForking, AgentSourceSessionForking {
            var validateInvocations: [AgentResumeInvocation?] = []
            var forkInvocations: [AgentResumeInvocation?] = []
            func validateFork(
                sessionID _: String,
                projectPath _: String,
                locatingWith invocation: AgentResumeInvocation?,
                inheriting _: Bool,
                targetProviderID _: String?,
                modelOptions _: AgentForkModelOptions?
            ) async throws {
                validateInvocations.append(invocation)
            }

            func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch {
                AgentForkLaunch(command: LaunchCommand(command: "codex", args: ["fork", sessionID, "-C", projectPath]))
            }

            func commandForFork(sessionID: String, projectPath: String, locatingWith invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
                forkInvocations.append(invocation)
                return AgentForkLaunch(command: LaunchCommand(command: "codex", args: ["fork", sessionID, "-C", projectPath]))
            }

            func commandForFork(sessionID: String, projectPath: String, targetProviderID _: String?) async throws -> AgentForkLaunch {
                try await commandForFork(sessionID: sessionID, projectPath: projectPath)
            }

            func commandForFork(
                sessionID: String,
                projectPath: String,
                targetProviderID _: String?,
                locatingWith invocation: AgentResumeInvocation?,
                modelOptions _: AgentForkModelOptions?
            ) async throws -> AgentForkLaunch {
                forkInvocations.append(invocation)
                return AgentForkLaunch(command: LaunchCommand(command: "codex", args: ["fork", sessionID, "-C", projectPath]))
            }

            func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
            func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
            func handleIngress(_: IngressFrame) async -> PluginEvent? { nil }
            func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
            func refreshProjects() async { }
            func install(configRoot _: String?) async throws -> InstallResult { .alreadyInstalled }
            func uninstall(configRoot _: String?) async throws { }
            func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "1") }
            func applySettings(_: Data) async -> SettingsResult { .applied }
            func shutdown() async { }
        }

        let core = RecordingCore()
        let invocation = AgentResumeInvocation(
            executable: "/opt/homebrew/bin/codex",
            arguments: [],
            configurationRoots: ["CODEX_HOME": "/home/c1"],
            providerID: "openai:c1",
            modelSelection: .init(model: "gpt-5.4", effort: "high")
        )
        var sourceContextCalls = 0
        var legacySourceInvocationCalls = 0
        var handoffIncludePreviewFlags: [Bool] = []
        var invocationModelFlags: [(skipRefresh: Bool, includeLiveModels: Bool)] = []

        let service = AgentForkService(
            source: { _ in source },
            core: { _ in core },
            refresh: { },
            sourceContext: { _ in
                sourceContextCalls += 1
                return .init(
                    settings: .init(providerID: "openai:c1", modelSelection: .init(model: "gpt-5.4", effort: "high")),
                    invocation: invocation
                )
            },
            sourceInvocation: { _ in
                legacySourceInvocationCalls += 1
                return invocation
            },
            sourceInvocationWithOptions: { _, scanMode, includeLiveModels in
                invocationModelFlags.append((scanMode.isPreloaded, includeLiveModels))
                return invocation
            },
            launch: { _, _, _, _, _, _ in "%99" },
            prepareHandoffWithOptions: { _, _, includePreview in
                handoffIncludePreviewFlags.append(includePreview)
                return .init(
                    targets: [.init(pluginID: "codex", displayName: "Codex", isNativeFork: true)],
                    preview: includePreview ? .init(
                        sourcePluginID: "codex",
                        sourceDisplayName: "Codex",
                        totalItemCount: 3,
                        includedItemCount: 3,
                        omittedItemCount: 0,
                        estimatedBytes: 128,
                        targetMaximumInputBytes: 65_536,
                        truncated: false
                    ) : nil,
                    unavailableReason: nil
                )
            }
        )

        try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].inspect = { path in
                .init(repositoryRoot: path, primaryRoot: path, head: "abc", relativeDirectory: "", hasUncommittedChanges: false)
            }
        } operation: {
            // 1. Lightweight prepare reuses single sourceContext for both settings and preflight, and defers Handoff preview.
            let light = try await service.prepare(source, includeHandoffPreview: false)
            #expect(sourceContextCalls == 1)
            #expect(legacySourceInvocationCalls == 0)
            #expect(invocationModelFlags.isEmpty)
            #expect(handoffIncludePreviewFlags == [false])
            #expect(light.handoffPreview == nil)
            #expect(light.handoffTargets?.count == 1)
            let recordedValidate = await core.validateInvocations
            #expect(recordedValidate.count == 1)
            #expect(recordedValidate.first??.providerID == "openai:c1")
            #expect(recordedValidate.first??.configurationRoots["CODEX_HOME"] == "/home/c1")

            // 2. Explicit includeHandoffPreview: true returns preview while still avoiding duplicate sourceInvocation.
            let full = try await service.prepare(source, includeHandoffPreview: true)
            #expect(sourceContextCalls == 2)
            #expect(handoffIncludePreviewFlags == [false, true])
            #expect(full.handoffPreview?.totalItemCount == 3)

            // 3. Fork with targetDefault and custom skips live model discovery; inheritSource keeps it enabled.
            _ = try await service.fork(ForkAgentSession(source: source, targetProviderID: "openai:c2", modelPolicy: .targetDefault))
            _ = try await service.fork(ForkAgentSession(
                source: source,
                targetProviderID: "openai:c2",
                modelPolicy: .custom,
                modelSelection: .init(model: "gpt-5.4", effort: "low")
            ))
            _ = try await service.fork(ForkAgentSession(source: source, targetProviderID: "openai:c2", modelPolicy: .inheritSource))
            #expect(invocationModelFlags.map(\.includeLiveModels) == [false, false, true])
            #expect(invocationModelFlags.map(\.skipRefresh) == [true, true, true])
        }
    }

    @Test("Targeted single-pane Fork process validation runs one display-message (zero list-panes/list-clients) and rejects switched conversation, cwd, or peer process")
    func targetedSinglePaneForkValidationEnforcesSecurityInvariants() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-single-pane-val-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = UUID().uuidString.lowercased()
        let identity = WorkspacePaneIdentity(serverID: "99:1700000000", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sep = String(PaneInfo.fieldSeparator)
        let currentCwd = LockIsolated(root.path)
        let currentSessionName = LockIsolated("work")
        let currentWindowID = LockIsolated("@1")
        let currentIdentity = LockIsolated(identity)
        let psOutput = LockIsolated("100 1 zsh\n101 100 codex\n")
        let activeSessionID = LockIsolated<String?>(sessionID)
        let tmuxCommands = LockIsolated<[String]>([])

        let makeSinglePaneRow: @Sendable () -> String = {
            let liveIdentity = currentIdentity.value
            let baseFields = [
                "%1", currentSessionName.value, "0", "0", "codex", currentCwd.value, "120", "40", "1", "Codex", "", "dev", "1",
                "", "", "", currentWindowID.value, liveIdentity.serverID,
                liveIdentity.sessionID.uuidString, liveIdentity.windowID.uuidString, liveIdentity.paneID.uuidString,
                "$1", "", "0", "", "",
            ]
            return (baseFields + ["100", "0"]).joined(separator: sep)
        }

        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1",
            sessionName: "work",
            tmuxWindowId: "@1",
            currentPath: root.path,
            agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "rt-101"),
            claudeSessionID: sessionID,
            workspaceIdentity: identity
        )))

        let savedIdentity = AgentSessionIdentity(source: source, processID: "101", runtimeID: "rt-101")

        let mutateDuringInvocation = LockIsolated<(@Sendable () -> Void)?>(nil)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[LoginShellPath.self] = .testValue
            $0[AgentSessionIdentityClient.self].load = { paneID in paneID == "%1" ? savedIdentity : nil }
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in pid == "101" ? "rt-101" : "rt-other" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in activeSessionID.value }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                mutateDuringInvocation.value?()
                // swiftlint:disable:next custom_no_number_decimals
                return AgentResumeInvocation(executable: "/usr/local/bin/codex", arguments: [], version: "codex-cli 0.180.0")
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data(psOutput.value.utf8), stderr: Data())
                }
                if let subcommand = args.first {
                    tmuxCommands.withValue { $0.append(subcommand) }
                }
                if args.first == "display-message" {
                    let fmt = args.last ?? ""
                    if fmt.contains("#{pane_pid}") {
                        return .init(exitCode: 0, stdout: Data((makeSinglePaneRow() + "\n").utf8), stderr: Data())
                    }
                    let base = makeSinglePaneRow()
                        .split(separator: PaneInfo.fieldSeparator, omittingEmptySubsequences: false)
                        .prefix(26).joined(separator: sep)
                    return .init(exitCode: 0, stdout: Data((base + "\n").utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            let settingsData = try JSONEncoder().encode(CodexSettings(commandPath: "/usr/local/bin/codex", exportTelemetry: false))
            await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: settingsData, marketplaceSource: root))
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([
                PaneState(
                    paneId: "%1",
                    sessionName: "work",
                    tmuxWindowId: "@1",
                    currentPath: root.path,
                    agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "rt-101"),
                    claudeSessionID: sessionID,
                    workspaceIdentity: identity
                ),
            ])
            let preloaded: [String: TmuxService.DetectedAgentPane] = [
                "%1": .init(path: root.path, pluginID: "codex", processIDs: ["101"], serverID: identity.serverID, serverProcessID: 99),
            ]

            // 1. Clean single-pane validation succeeds with ZERO `list-panes` or `list-clients` calls!
            tmuxCommands.setValue([])
            let inv = try await coordinator.agentForkSourceInvocation(
                source,
                scanMode: .preloaded(preloaded),
                includeLiveModels: false
            )
            #expect(inv.executable == "/usr/local/bin/codex")
            #expect(!tmuxCommands.value.contains("list-panes"))
            #expect(!tmuxCommands.value.contains("list-clients"))
            #expect(tmuxCommands.value.filter { $0 == "display-message" }.count == 2) // 1 in captureAgentBinding + 1 in validateForkProcess

            // 2. Rejects when source Codex process switches to a different conversation during validation.
            let checkCount = LockIsolated(0)
            await withDependencies {
                $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in
                    let n = checkCount.withValue { $0 += 1; return $0 }
                    return n == 1 ? sessionID : UUID().uuidString.lowercased()
                }
            } operation: {
                await #expect(throws: AgentRestartError.self) {
                    _ = try await coordinator.agentForkSourceInvocation(
                        source,
                        scanMode: .preloaded(preloaded),
                        includeLiveModels: false
                    )
                }
            }

            // 3. Rejects when a second independent Agent process appears mid-flight during invocation.
            mutateDuringInvocation.setValue {
                psOutput.setValue("100 1 zsh\n101 100 codex\n102 100 codex\n")
            }
            await #expect(throws: AgentForkError.self) {
                _ = try await coordinator.agentForkSourceInvocation(
                    source,
                    scanMode: .preloaded(preloaded),
                    includeLiveModels: false
                )
            }

            // 4. Rejects when the pane directory changes mid-flight during invocation.
            psOutput.setValue("100 1 zsh\n101 100 codex\n")
            mutateDuringInvocation.setValue {
                currentCwd.setValue("/elsewhere")
            }
            await #expect(throws: AgentForkError.self) {
                _ = try await coordinator.agentForkSourceInvocation(
                    source,
                    scanMode: .preloaded(preloaded),
                    includeLiveModels: false
                )
            }

            // 5. R02: Rejects when the pane moves to another tmux session, tmux window, or workspace window/session UUID mid-flight!
            currentCwd.setValue(root.path)
            mutateDuringInvocation.setValue {
                currentSessionName.setValue("moved-session")
            }
            await #expect(throws: AgentForkError.self) {
                _ = try await coordinator.agentForkSourceInvocation(
                    source,
                    scanMode: .preloaded(preloaded),
                    includeLiveModels: false
                )
            }

            currentSessionName.setValue("work")
            mutateDuringInvocation.setValue {
                currentWindowID.setValue("@99")
            }
            await #expect(throws: AgentForkError.self) {
                _ = try await coordinator.agentForkSourceInvocation(
                    source,
                    scanMode: .preloaded(preloaded),
                    includeLiveModels: false
                )
            }

            currentWindowID.setValue("@1")
            mutateDuringInvocation.setValue {
                currentIdentity.setValue(WorkspacePaneIdentity(
                    serverID: identity.serverID,
                    sessionID: identity.sessionID,
                    windowID: UUID(),
                    paneID: identity.paneID
                ))
            }
            await #expect(throws: AgentForkError.self) {
                _ = try await coordinator.agentForkSourceInvocation(
                    source,
                    scanMode: .preloaded(preloaded),
                    includeLiveModels: false
                )
            }

            currentIdentity.setValue(identity)
            mutateDuringInvocation.setValue {
                currentIdentity.setValue(WorkspacePaneIdentity(
                    serverID: identity.serverID,
                    sessionID: UUID(),
                    windowID: identity.windowID,
                    paneID: identity.paneID
                ))
            }
            await #expect(throws: AgentForkError.self) {
                _ = try await coordinator.agentForkSourceInvocation(
                    source,
                    scanMode: .preloaded(preloaded),
                    includeLiveModels: false
                )
            }

            // 6. R01/R02 (Round 2): State mutating INSIDE async `codexSessionID` (while returning
            //    original UUID) MUST be rejected by post-await final identity check on BOTH Fork
            //    (`validateForkProcess`) and Restart/Handoff (`captureAgentForkIdentity`).
            currentIdentity.setValue(identity)
            mutateDuringInvocation.setValue(nil)
            await withDependencies {
                $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in
                    // Mutate Host pane state during the async probe, yet return original `sessionID`!
                    await MainActor.run {
                        coordinator.windowManager.setPaneStatesForPreview([
                            PaneState(
                                paneId: "%1",
                                sessionName: "work",
                                tmuxWindowId: "@1",
                                currentPath: "/changed-during-async-probe",
                                agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "rt-101"),
                                claudeSessionID: sessionID,
                                workspaceIdentity: identity
                            ),
                        ])
                    }
                    return sessionID
                }
            } operation: {
                await #expect(throws: AgentRestartError.self) {
                    _ = try await coordinator.captureAgentForkIdentity(source, scanMode: .preloaded(preloaded))
                }
            }
            // Restore pane state and verify `validateForkProcess` rejects when mutation happens on the 2nd check (inside `validateForkProcess`).
            coordinator.windowManager.setPaneStatesForPreview([
                PaneState(
                    paneId: "%1",
                    sessionName: "work",
                    tmuxWindowId: "@1",
                    currentPath: root.path,
                    agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "rt-101"),
                    claudeSessionID: sessionID,
                    workspaceIdentity: identity
                ),
            ])
            let asyncCheckIndex = LockIsolated(0)
            await withDependencies {
                $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in
                    let n = asyncCheckIndex.withValue { $0 += 1; return $0 }
                    if n == 2 {
                        await MainActor.run {
                            coordinator.windowManager.setPaneStatesForPreview([
                                PaneState(
                                    paneId: "%1",
                                    sessionName: "work",
                                    tmuxWindowId: "@1",
                                    currentPath: "/changed-during-validate-probe",
                                    agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "rt-101"),
                                    claudeSessionID: sessionID,
                                    workspaceIdentity: identity
                                ),
                            ])
                        }
                    }
                    return sessionID
                }
            } operation: {
                await #expect(throws: AgentForkError.self) {
                    _ = try await coordinator.agentForkSourceInvocation(
                        source,
                        scanMode: .preloaded(preloaded),
                        includeLiveModels: false
                    )
                }
            }

            await registry.disable("codex")
        }
    }

    @Test("R01: Antigravity live conversation verification blocks same-PID conversation switches and unverified process-detected sessions before ACP copy or Worktree creation")
    func antigravityLiveConversationVerificationBlocksSamePIDSwitchAndUnverifiedSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r01-agy-live-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionA = "11111111-1111-4111-8111-111111111111"
        let sessionB = "22222222-2222-4222-8222-222222222222"
        let childID = "33333333-3333-4333-8333-333333333333"
        let identity = WorkspacePaneIdentity(serverID: "99:1700000001", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sep = String(PaneInfo.fieldSeparator)
        let agyBin = root.appendingPathComponent("agy")
        try Data("#!/bin/sh\necho 1.6.4\n".utf8).write(to: agyBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agyBin.path)

        let makeSinglePaneRow: @Sendable () -> String = {
            let baseFields = [
                "%7", "work", "0", "0", "agy", root.path, "120", "40", "1", "Antigravity", "", "dev", "1",
                "", "", "", "@7", identity.serverID,
                identity.sessionID.uuidString, identity.windowID.uuidString, identity.paneID.uuidString,
                "$1", "", "0", "", "",
            ]
            return (baseFields + ["700", "0"]).joined(separator: sep)
        }

        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%7",
            sessionName: "work",
            tmuxWindowId: "@7",
            currentPath: root.path,
            agentSession: .init(paneId: "%7", pluginID: "antigravity", state: .idle, processRuntimeID: "rt-701"),
            claudeSessionID: sessionA,
            workspaceIdentity: identity
        )))
        let savedIdentity = AgentSessionIdentity(source: source, processID: "701", runtimeID: "rt-701")

        let liveAgySession = LockIsolated<String?>(sessionA)
        let mutateDuringInvocation = LockIsolated<(@Sendable () -> Void)?>(nil)
        let acpForkCalls = LockIsolated(0)
        let worktreeCalls = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[LoginShellPath.self] = .testValue
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentSessionIdentityClient.self].load = { paneID in paneID == "%7" ? savedIdentity : nil }
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in pid == "701" ? "rt-701" : nil }
            $0[AntigravityProcessSessionClient.self].sessionID = { _, _ in liveAgySession.value }
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                acpForkCalls.withValue { $0 += 1 }
                return childID
            }
            $0[AgentForkWorktreeClient.self].create = { _, _ in
                worktreeCalls.withValue { $0 += 1 }
                return root.appendingPathComponent(".worktrees/wt-agy").path
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                mutateDuringInvocation.value?()
                return AgentResumeInvocation(
                    executable: agyBin.path,
                    arguments: ["--no-server", "--settings", #"{"agentViewOnStart":false}"#],
                    version: "1.6.4",
                    processVersion: "1.6.4"
                )
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("700 1 zsh\n701 700 agy\n".utf8), stderr: Data())
                }
                if args == ["--version"] {
                    return .init(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data())
                }
                if args.first == "display-message" {
                    let fmt = args.last ?? ""
                    if fmt.contains("#{pane_pid}") {
                        return .init(exitCode: 0, stdout: Data((makeSinglePaneRow() + "\n").utf8), stderr: Data())
                    }
                    let base = makeSinglePaneRow()
                        .split(separator: PaneInfo.fieldSeparator, omittingEmptySubsequences: false)
                        .prefix(26).joined(separator: sep)
                    return .init(exitCode: 0, stdout: Data((base + "\n").utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("antigravity", core: agyCore)
            coordinator.pluginRegistry = registry

            let preloaded: [String: TmuxService.DetectedAgentPane] = [
                "%7": .init(path: root.path, pluginID: "antigravity", processIDs: ["701"], serverID: identity.serverID, serverProcessID: 99),
            ]
            let resetProcessDetectedPane: @MainActor () -> Void = {
                coordinator.windowManager.setPaneStatesForPreview([
                    PaneState(
                        paneId: "%7",
                        sessionName: "work",
                        tmuxWindowId: "@7",
                        currentPath: root.path,
                        agentSession: nil,
                        claudeSessionID: nil,
                        workspaceIdentity: identity
                    ),
                ])
                _ = coordinator.windowManager.reconcileDetectedAgentSessions(preloaded)
                coordinator.windowManager.setPaneStatesForPreview([
                    PaneState(
                        paneId: "%7",
                        sessionName: "work",
                        tmuxWindowId: "@7",
                        currentPath: root.path,
                        agentSession: .init(paneId: "%7", pluginID: "antigravity", state: .idle, processRuntimeID: "rt-701"),
                        claudeSessionID: sessionA,
                        workspaceIdentity: identity
                    ),
                ])
            }
            resetProcessDetectedPane()
            #expect(coordinator.windowManager.isProcessDetectedAgentPane("%7"))

            let forkService = AgentForkService(
                source: { paneID in coordinator.windowManager.paneStates[paneID].flatMap(AgentForkSource.init(pane:)) },
                core: { id in coordinator.pluginRegistry?.core(id) as? any AgentSessionForking },
                refresh: { },
                refreshScan: { preloaded },
                inheritWithOptions: { src, projectPath, scanMode in
                    try await coordinator.inheritedAgentForkLaunch(src, projectPath: projectPath, scanMode: scanMode)
                },
                sourceInvocationWithOptions: { src, scanMode, includeLiveModels in
                    try await coordinator.agentForkSourceInvocation(src, scanMode: scanMode, includeLiveModels: includeLiveModels)
                },
                launch: { _, _, _, _, _, _ in "%99" }
            )

            // 1. Same-PID switch A -> B mid-flight during invocation under targetDefault, custom, and inherit (with worktree):
            //    ALL reject before ACP copy (acpForkCalls == 0) and before Worktree creation (worktreeCalls == 0).
            for request in [
                ForkAgentSession(source: source, modelPolicy: .targetDefault),
                ForkAgentSession(source: source, worktree: .init(name: "wt-r01-custom", expectedHead: "deadbeef"), modelPolicy: .custom, modelSelection: .init(model: "gemini-4-neon-low", effort: nil)),
                ForkAgentSession(source: source, worktree: .init(name: "wt-r01-inherit", expectedHead: "deadbeef"), inheritsSourceConfiguration: true),
            ] {
                resetProcessDetectedPane()
                liveAgySession.setValue(sessionA)
                mutateDuringInvocation.setValue {
                    liveAgySession.setValue(sessionB)
                }
                await #expect(throws: Error.self) {
                    _ = try await forkService.fork(request)
                }
            }
            #expect(acpForkCalls.value == 0)
            #expect(worktreeCalls.value == 0)

            // 2. Process-detected Antigravity whose live conversation becomes unverified (`nil`) mid-flight:
            //    rejects fail-closed with ZERO ACP copy and ZERO Worktree creation.
            resetProcessDetectedPane()
            liveAgySession.setValue(sessionA)
            mutateDuringInvocation.setValue {
                liveAgySession.setValue(nil)
            }
            await #expect(throws: Error.self) {
                _ = try await forkService.fork(ForkAgentSession(
                    source: source,
                    worktree: .init(name: "wt-r01-nil", expectedHead: "deadbeef"),
                    modelPolicy: .targetDefault
                ))
            }
            #expect(acpForkCalls.value == 0)
            #expect(worktreeCalls.value == 0)

            // 3. Sibling Restart/Handoff capture path also rejects switched Antigravity conversation.
            resetProcessDetectedPane()
            liveAgySession.setValue(sessionB)
            mutateDuringInvocation.setValue(nil)
            await #expect(throws: AgentRestartError.self) {
                _ = try await coordinator.captureAgentForkIdentity(source, scanMode: .preloaded(preloaded))
            }

            // 3b. R01/R02 (Round 2): Pane state mutating INSIDE async Antigravity `sessionID` probe
            //     (while still returning original `sessionA`) MUST reject with ZERO ACP copy and ZERO Worktree!
            resetProcessDetectedPane()
            liveAgySession.setValue(sessionA)
            mutateDuringInvocation.setValue(nil)
            let agyAsyncCall = LockIsolated(0)
            await withDependencies {
                $0[AntigravityProcessSessionClient.self].sessionID = { _, _ in
                    let n = agyAsyncCall.withValue { $0 += 1; return $0 }
                    if n >= 2 {
                        await MainActor.run {
                            coordinator.windowManager.setPaneStatesForPreview([
                                PaneState(
                                    paneId: "%7",
                                    sessionName: "work",
                                    tmuxWindowId: "@7",
                                    currentPath: "/moved-during-agy-probe",
                                    agentSession: .init(paneId: "%7", pluginID: "antigravity", state: .idle, processRuntimeID: "rt-701"),
                                    claudeSessionID: sessionA,
                                    workspaceIdentity: identity
                                ),
                            ])
                        }
                    }
                    return sessionA
                }
            } operation: {
                await #expect(throws: Error.self) {
                    _ = try await forkService.fork(ForkAgentSession(
                        source: source,
                        worktree: .init(name: "wt-r01-postawait", expectedHead: "deadbeef"),
                        modelPolicy: .targetDefault
                    ))
                }
            }
            #expect(acpForkCalls.value == 0)
            #expect(worktreeCalls.value == 0)

            // 4. Preserved path: unchanged live conversation A succeeds with 1 ACP fork + 1 worktree create.
            resetProcessDetectedPane()
            liveAgySession.setValue(sessionA)
            mutateDuringInvocation.setValue(nil)
            let launchedPane = try await forkService.fork(ForkAgentSession(
                source: source,
                worktree: .init(name: "wt-r01-ok", expectedHead: "deadbeef"),
                modelPolicy: .targetDefault
            ))
            #expect(launchedPane == "%99")
            #expect(acpForkCalls.value == 1)
            #expect(worktreeCalls.value == 1)
        }
    }
}

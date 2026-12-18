import ConcurrencyExtras
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import PiPluginCore
import Testing
@testable import AntigravityPluginCore
@testable import CtrlxServerFeature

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
            #expect(fixture.refreshes == 3)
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
}

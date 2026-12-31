import CtrlxLoopbackTestSupport
import CtrlxServerWorkflowsTestSupport
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor @Suite(.serialized)
struct OrbieSessionPlacementTests {
    @Test
    func existingRolesMoveIntoTheOriginalSessionWithoutRestarting() async throws {
        try await withTmux { tmux, host, _ in
            let unrelated = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40)
            let main = try await tmux.createSession(baseName: "Orbie-renamed", width: 120, height: 40)
            let old = try await tmux.createSession(baseName: "Expert", width: 120, height: 40)
            var source = try await tmux.captureWorkspacePane(target: old.paneId)
            for _ in 0..<100 where source.info.currentPath.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
                source = try await tmux.captureWorkspacePane(target: old.paneId)
            }
            try #require(!source.info.currentPath.isEmpty)
            let anchor = try await tmux.captureWorkspacePane(target: main.paneId)
            let process = try await tmux.runTmuxCommand(["display-message", "-p", "-t", old.paneId, "#{pane_pid}"])
            let placement = OrbieSessionPlacement(hostID: host, tmux: tmux)
            try await placement.consolidate([
                .init(hostID: host, paneID: anchor.identity.paneID),
                .init(hostID: host, paneID: source.identity.paneID),
            ], anchor: anchor.identity)
            let moved = try await tmux.captureWorkspacePane(target: old.paneId)
            #expect(moved.identity.isSamePane(as: source.identity))
            #expect(moved.identity.isSameWindow(as: source.identity))
            #expect(moved.identity.isSameSession(as: anchor.identity))
            #expect(moved.info.currentPath == source.info.currentPath)
            let after = try await tmux.runTmuxCommand(["display-message", "-p", "-t", old.paneId, "#{pane_pid}"])
            #expect(after.stdoutString == process.stdoutString)
            let ordinary = try await tmux.captureWorkspacePane(target: unrelated.paneId)
            #expect(ordinary.info.sessionName == "Orbie" && ordinary.identity.sessionID != moved.identity.sessionID)
            let destination = try await placement.destination(anchor: nil)
            #expect(destination?.name == "Orbie-renamed")
            let listed = try await linkedPaneLocations(tmux)
            #expect(listed.filter { $0.sessionName == "Orbie-renamed" }.allSatisfy { $0.orbieHostID == host })
            #expect(listed.first { $0.sessionName == "Orbie" }?.orbieHostID == nil)
        }
    }

    @Test
    func splitRoleLeavesOtherProjectPanesInPlace() async throws {
        try await withTmux { tmux, host, _ in
            let main = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40)
            let project = try await tmux.createSession(baseName: "project", width: 120, height: 40)
            let original = try await tmux.captureWorkspacePane(target: project.paneId)
            let split = try await tmux.splitPane(project.paneId, horizontal: true)
            let source = try await tmux.captureWorkspacePane(target: split)
            let anchor = try await tmux.captureWorkspacePane(target: main.paneId)
            let placement = OrbieSessionPlacement(hostID: host, tmux: tmux)
            try await placement.consolidate([.init(hostID: host, paneID: source.identity.paneID)], anchor: anchor.identity)
            let moved = try await tmux.captureWorkspacePane(target: split)
            let retained = try await tmux.captureWorkspacePane(target: project.paneId)
            #expect(moved.identity.isSamePane(as: source.identity))
            #expect(moved.identity.isSameSession(as: anchor.identity))
            #expect(moved.identity.windowID != original.identity.windowID)
            #expect(retained.identity == original.identity && retained.info.sessionName == project.sessionName)
        }
    }

    @Test
    func concurrentCreationAndMainReplacementReuseOneSessionAndCreationTokens() async throws {
        try await withTmux { tmux, host, _ in
            let placement = OrbieSessionPlacement(hostID: host, tmux: tmux)
            let firstID = UUID(), secondID = UUID(), replacementID = UUID()
            func create(_ token: UUID, session: AgentWorkflowAgentCreation.Session?) async throws -> AgentWorkflowCreatedAgent {
                let pane: String
                let server: String
                if let session {
                    pane = try await tmux.newWindow(sessionName: session.name, windowName: token.uuidString, expectedWorkspacePane: session.identity, creationID: token)
                    server = session.identity.serverID
                } else {
                    let created = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40, creationID: token, sessionOptions: placement.sessionOptions)
                    pane = created.paneId
                    server = created.serverID
                }
                return .init(paneID: pane, scope: .init(hostID: host, serverID: server), pluginID: "codex")
            }
            let first = Task { try await placement.launch(anchor: nil) { try await create(firstID, session: $0) } }
            let second = Task { try await placement.launch(anchor: nil) { try await create(secondID, session: $0) } }
            let a = try await first.value, b = try await second.value
            #expect(a.sessionID == b.sessionID && a.paneID != b.paneID)
            let rows = try await tmux.runTmuxCommand(["list-panes", "-a", "-F", OrbieCreationEvidence.format])
            #expect(try OrbieCreationEvidence.locate(firstID, output: rows.stdoutString)?.isSamePane(as: a) == true)
            #expect(try OrbieCreationEvidence.locate(secondID, output: rows.stdoutString)?.isSamePane(as: b) == true)
            let pane = try #require(tmux.panes.first { $0.workspaceIdentity?.paneID == a.paneID })
            try await tmux.killPane(pane.paneId, expectedWorkspacePane: a)
            let replacement = try await placement.launch(anchor: a) { try await create(replacementID, session: $0) }
            #expect(replacement.sessionID == b.sessionID)
            let sessions = try await tmux.runTmuxCommand(["list-sessions", "-F", "#{session_id}"])
            #expect(sessions.stdoutString.split(separator: "\n").count == 1)
        }
    }

    @Test(arguments: [false, true])
    func firstInspectionCannotRaceAnotherLaunchOrAssociation(associate: Bool) async throws {
        try await withTmux { tmux, host, socket in
            let candidate = try await tmux.createSession(baseName: "project", width: 120, height: 40)
            let source = try await tmux.captureWorkspacePane(target: candidate.paneId)
            let reads = LockIsolated(0)
            let ownerOption = OrbieSessionPlacement.ownerOption
            let (gate, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            let runner = ProcessRunner.liveValue
            try await withDependencies {
                $0[ProcessRunner.self].run = { executable, arguments, environment, timeout in
                    let result = try await runner.run(executable, arguments, environment, timeout)
                    if arguments.contains("list-sessions"), arguments.contains(where: { $0.contains(ownerOption) }) {
                        let number = reads.withValue { $0 += 1
                            return $0
                        }
                        if number == 1 {
                            for await _ in gate { }
                        }
                    }
                    return result
                }
            } operation: {
                let raced = TmuxService(tmuxPath: "/opt/homebrew/bin/tmux", socketPath: socket)
                let placement = OrbieSessionPlacement(hostID: host, tmux: raced)
                let firstToken = UUID(), secondToken = UUID()
                let first = Task { try await self.launchTestRole(placement, tmux: raced, token: firstToken) }
                for _ in 0..<200 where reads.value == 0 {
                    try await Task.sleep(for: .milliseconds(5))
                }
                try #require(reads.value == 1)
                let second = Task {
                    if associate {
                        return try await placement.associate(source.identity, anchor: nil)
                    }
                    return try await self.launchTestRole(placement, tmux: raced, token: secondToken)
                }
                try await Task.sleep(for: .milliseconds(200))
                #expect(reads.value == 1)
                release.finish()
                let a = try await first.value, b = try await second.value
                #expect(a.sessionID == b.sessionID && a.paneID != b.paneID)
                let next = try await launchTestRole(placement, tmux: raced, token: UUID())
                #expect(next.sessionID == a.sessionID)
                let marked = try await raced.runTmuxCommand(["list-sessions", "-F", "#{\(OrbieSessionPlacement.ownerOption)}"])
                #expect(marked.stdoutString.split(separator: "\n").filter { $0 == Substring(host.uuidString) }.count == 1)
                let tokens = try await raced.runTmuxCommand(["list-panes", "-a", "-F", OrbieCreationEvidence.format])
                #expect(try OrbieCreationEvidence.locate(firstToken, output: tokens.stdoutString)?.isSamePane(as: a) == true)
                if !associate {
                    #expect(try OrbieCreationEvidence.locate(secondToken, output: tokens.stdoutString)?.isSamePane(as: b) == true)
                }
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func linkAddedAfterInspectionPreventsMovingEitherWindowOrSplit(split: Bool, sameSession: Bool) async throws {
        try await withTmux { tmux, _, socket in
            let main = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40)
            let project = try await tmux.createSession(baseName: "project", width: 120, height: 40)
            let other = try await tmux.createSession(baseName: "other", width: 120, height: 40)
            let sourceID = split ? try await tmux.splitPane(project.paneId, horizontal: true) : project.paneId
            let source = try await tmux.captureWorkspacePane(target: sourceID)
            let anchor = try await tmux.captureWorkspacePane(target: main.paneId)
            let destination = AgentWorkflowAgentCreation.Session(name: main.sessionName, identity: anchor.identity, directory: anchor.info.currentPath)
            let linked = LockIsolated(false)
            let runner = ProcessRunner.liveValue
            try await withDependencies {
                $0[ProcessRunner.self].run = { executable, arguments, environment, timeout in
                    if
                        arguments.contains("if-shell"), arguments.contains(where: { $0.contains(split ? "break-pane" : "move-window") }), linked.withValue({ value in
                            guard !value else { return false }
                            value = true
                            return true
                        }) {
                        let result = try await runner.run(executable, ["-S", socket, "link-window", "-s", sourceID, "-t", TmuxService.sessionTarget(sameSession ? project.sessionName : other.sessionName)], nil, nil)
                        guard result.isSuccess else { throw TmuxError.commandFailed(message: result.stderrString) }
                    }
                    return try await runner.run(executable, arguments, environment, timeout)
                }
            } operation: {
                let raced = TmuxService(tmuxPath: "/opt/homebrew/bin/tmux", socketPath: socket)
                await #expect(throws: (any Error).self) { try await raced.moveRolePane(source.identity, to: destination) }
            }
            #expect(linked.value)
            let panes = try await linkedPaneLocations(tmux)
            #expect(panes.filter { $0.sessionName == main.sessionName }.count == 1)
            #expect(Set(panes.filter { $0.workspaceIdentity?.paneID == source.identity.paneID }.map(\.sessionName)) == Set(sameSession ? [project.sessionName] : [project.sessionName, other.sessionName]))
            #expect(panes.filter { $0.sessionName == project.sessionName }.count == (split ? 2 : 1) * (sameSession ? 2 : 1))
        }
    }

    @Test(arguments: [false, true])
    func firstAssociationWorksWithoutCreatingTheMainAgent(remote: Bool) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                let project = try await tmux.createSession(baseName: "project", width: 120, height: 40)
                let ordinary = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40)
                let original = try await tmux.captureWorkspacePane(target: project.paneId)
                let pid = try await tmux.runTmuxCommand(["display-message", "-p", "-t", project.paneId, "#{pane_pid}"])
                _ = try f.create(UUID(), pluginID: "codex", title: "Existing", directory: f.root.path)
                f.observations[0].workspacePane = original.identity
                f.observations[0].paneID = project.paneId
                f.beforeScan = { [weak f] in
                    let current = try await tmux.captureWorkspacePane(target: project.paneId)
                    f?.observations[0].workspacePane = current.identity
                }
                let coordinator = makeCoordinator(f, socket: socket)
                coordinator.orbie = await f.orbie()
                await coordinator.orbie?.setEnabled(true)
                try #require(coordinator.orbie?.record?.enabled == true && coordinator.orbie?.record?.creation == nil)
                coordinator.orbieSessionPlacement = OrbieSessionPlacement(hostID: f.hostID, tmux: coordinator.tmuxService)
                coordinator.setupOrbiters(hostID: f.hostID, paths: f.paths, interaction: f.interaction)
                let service = try #require(coordinator.orbiters)
                await service.refresh()
                let candidate = try #require(service.instances.first)
                let id: String
                if remote {
                    let response = try await coordinator.handleOrbieChat(.init(.associate(candidate), expectedHostID: f.hostID))
                    id = try #require(response.createdConversationID)
                } else {
                    id = try await service.associate(candidate)
                }
                let record = try #require(service.record(forChatID: id))
                let moved = try await tmux.captureWorkspacePane(target: project.paneId)
                #expect(record.agentID == candidate.agentID && record.binding?.conversationID == candidate.conversationID)
                #expect(moved.identity.isSamePane(as: original.identity) && moved.info.sessionName == "Orbie-2")
                #expect(record.pane == moved.identity && coordinator.orbie?.record?.creation == nil)
                let after = try await tmux.runTmuxCommand(["display-message", "-p", "-t", project.paneId, "#{pane_pid}"])
                #expect(pid.stdoutString == after.stdoutString)
                let retained = try await tmux.captureWorkspacePane(target: ordinary.paneId)
                #expect(retained.info.sessionName == "Orbie")
                #expect(await tmux.refreshPanes().count == 2)
                await service.shutdown()
                coordinator.orbiters = nil
                coordinator.orbie = nil
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test
    func targetedForkLeavesAssociatedSourceInItsProjectSplit() async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let main = try await launchTestRole(placement, tmux: tmux, token: UUID())
                let project = try await tmux.createSession(baseName: "project", width: 120, height: 40)
                let split = try await tmux.splitPane(project.paneId, horizontal: true)
                let sibling = try await tmux.captureWorkspacePane(target: project.paneId)
                let source = try await tmux.captureWorkspacePane(target: split)
                _ = try f.create(UUID(), pluginID: "codex", title: "Working", directory: f.root.path)
                f.observations[0].workspacePane = source.identity
                f.observations[0].paneID = split
                f.observations[0].readiness = .busy
                let instance = f.observations[0].instance(hostID: f.hostID, id: UUID())
                let record = OrbiterRecord(agentID: instance.agentID, binding: instance, pane: source.identity)
                let store = OrbiterStore(paths: f.paths, hostID: f.hostID)
                try await store.save(.init(hostID: f.hostID, agents: [record]))
                let coordinator = makeCoordinator(f, socket: socket)
                coordinator.orbieSessionPlacement = placement
                let service = OrbiterService(store: store, interaction: f.interaction, enabled: { true }, forkSource: { throw CancellationError() }, launch: { intent in
                    let pane = try await self.launchTestRole(placement, tmux: tmux, token: intent.id)
                    await coordinator.refreshOrbiterForkPlacement(.init(hostID: f.hostID, paneID: pane.paneID), creationID: intent.id)
                    return pane
                }, locateCreation: { _ in nil })
                coordinator.orbiters = service
                let id = try await service.forkForOrbie(
                    .init(title: "Child", directory: f.root.path), caller: .init(hostID: f.hostID, paneID: main.paneID),
                    sourceID: record.id, conversationID: instance.conversationID, runtimeID: instance.processRuntimeID
                )
                let child = try #require(service.record(forChatID: id)?.pane)
                #expect(child.isSameSession(as: main))
                #expect(try await tmux.captureWorkspacePane(target: split).identity == source.identity)
                #expect(try await tmux.captureWorkspacePane(target: project.paneId).identity == sibling.identity)
                #expect(f.writes.isEmpty)
                coordinator.orbiters = nil
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test
    func aLegacyMigrationFailureDoesNotInvalidateVerifiedCreation() async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let main = try await launchTestRole(placement, tmux: tmux, token: UUID())
                let legacy = try await tmux.createSession(baseName: "legacy", width: 120, height: 40)
                let other = try await tmux.createSession(baseName: "project", width: 120, height: 40)
                let old = try await tmux.captureWorkspacePane(target: legacy.paneId)
                let linked = try await tmux.runTmuxCommand(["link-window", "-s", legacy.paneId, "-t", TmuxService.sessionTarget(other.sessionName)])
                try #require(linked.isSuccess)
                let oldRecord = OrbiterRecord(bot: OrbiterBot(), agentID: .init(hostID: f.hostID, paneID: old.identity.paneID), pane: old.identity)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [oldRecord]))
                let coordinator = makeCoordinator(f, socket: socket)
                coordinator.orbieSessionPlacement = placement
                var launches = 0
                let store = OrbiterStore(paths: f.paths, hostID: f.hostID)
                let service = OrbiterService(store: store, interaction: f.interaction, enabled: { true }, forkSource: { throw CancellationError() }, launch: { intent in
                    launches += 1
                    let pane = try await self.launchTestRole(placement, tmux: tmux, token: intent.id)
                    await coordinator.refreshOrbieSessionPlacement(additional: [.init(hostID: f.hostID, paneID: pane.paneID)])
                    return pane
                }, locateCreation: { _ in nil })
                coordinator.orbiters = service
                let draft = OrbiterDraft(title: "New role", goal: "Keep this draft", directory: f.root.path)
                let id = try await service.create(pluginID: "codex", providerID: nil, configuration: draft)
                let record = try #require(service.record(forChatID: id))
                let created = try #require(record.pane)
                let token = try #require(record.creation?.id)
                #expect(coordinator.orbieSessionPlacementIssue?.contains("linked") == true)
                #expect(service.issue == nil && service.drafts[id] == "Keep this draft")
                #expect(try await store.load().agents.contains { $0.agentID == record.agentID && $0.pane == created })
                #expect(try await service.create(pluginID: "codex", providerID: nil, configuration: draft, reuseCreation: true) == id)
                #expect(launches == 1)
                let confirmed = try await tmux.captureWorkspacePane(target: #require(tmux.panes.first { $0.workspaceIdentity?.paneID == created.paneID }).paneId)
                #expect(confirmed.identity == created && created.sessionID == main.sessionID)
                let tokens = try await tmux.runTmuxCommand(["list-panes", "-a", "-F", OrbieCreationEvidence.format])
                #expect(try OrbieCreationEvidence.locate(token, output: tokens.stdoutString)?.isSamePane(as: created) == true)
                let unchanged = try await linkedPaneLocations(tmux).filter { $0.workspaceIdentity?.paneID == old.identity.paneID }
                #expect(Set(unchanged.map(\.sessionName)) == [legacy.sessionName, other.sessionName])
                try await tmux.killSession(other.sessionName)
                await coordinator.refreshOrbieSessionPlacement()
                #expect(coordinator.orbieSessionPlacementIssue == nil)
                let moved = try await tmux.captureWorkspacePane(target: legacy.paneId)
                #expect(moved.identity.isSamePane(as: old.identity) && moved.identity.sessionID == created.sessionID)
                await coordinator.orbiters?.shutdown()
                coordinator.orbiters = nil
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test
    func theNewRolesOwnPlacementFailureStillRejectsCreationAndReleasesTheQueue() async throws {
        try await withTmux { tmux, host, _ in
            let placement = OrbieSessionPlacement(hostID: host, tmux: tmux)
            let main = try await launchTestRole(placement, tmux: tmux, token: UUID())
            let unrelated = try await tmux.createSession(baseName: "project", width: 120, height: 40)
            await #expect(throws: AgentWorkflowError.self) {
                try await placement.launch(anchor: nil) { _ in
                    .init(paneID: unrelated.paneId, scope: .init(hostID: host, serverID: unrelated.serverID), pluginID: "codex")
                }
            }
            let next = try await launchTestRole(placement, tmux: tmux, token: UUID())
            #expect(next.sessionID == main.sessionID)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func failedAssociationCleansOnlyItsOwnPlaceholder(existingDestination: Bool, cancelled: Bool) async throws {
        try await withTmux { tmux, host, _ in
            let placement = OrbieSessionPlacement(hostID: host, tmux: tmux)
            let ordinary = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40)
            if existingDestination {
                _ = try await launchTestRole(placement, tmux: tmux, token: UUID())
            }
            let project = try await tmux.createSession(baseName: "project", width: 120, height: 40)
            let other = try await tmux.createSession(baseName: "other", width: 120, height: 40)
            let source = try await tmux.captureWorkspacePane(target: project.paneId)
            if !cancelled {
                let linked = try await tmux.runTmuxCommand(["link-window", "-s", project.paneId, "-t", TmuxService.sessionTarget(other.sessionName)])
                try #require(linked.isSuccess)
            }
            let before = try await linkedPaneLocations(tmux)
            await #expect(throws: (any Error).self) {
                try await placement.associate(source.identity, anchor: nil) {
                    if cancelled {
                        throw CancellationError()
                    }
                }
            }
            let after = try await linkedPaneLocations(tmux)
            #expect(Set(after.map(\.paneId)) == Set(before.map(\.paneId)))
            #expect(after.count == before.count)
            let retained = try await tmux.captureWorkspacePane(target: ordinary.paneId)
            #expect(retained.info.sessionName == "Orbie")
            try await tmux.killSession(other.sessionName)
            let moved = try await placement.associate(source.identity, anchor: nil)
            #expect(moved.isSamePane(as: source.identity))
            let final = try await linkedPaneLocations(tmux)
            #expect(final.filter { $0.workspaceIdentity?.sessionID == moved.sessionID }.count == (existingDestination ? 2 : 1))
        }
    }

    @Test
    func failedBootstrapReplyAlsoCleansTheMarkedPlaceholder() async throws {
        try await withTmux { tmux, host, socket in
            let source = try await tmux.createSession(baseName: "project", width: 120, height: 40)
            let original = try await tmux.captureWorkspacePane(target: source.paneId)
            let failed = LockIsolated(false)
            let runner = ProcessRunner.liveValue
            try await withDependencies {
                $0[ProcessRunner.self].run = { executable, arguments, environment, timeout in
                    let result = try await runner.run(executable, arguments, environment, timeout)
                    if
                        arguments.contains("if-shell"), arguments.contains(where: { $0.contains("display-message") && $0.contains("#{pane_id}") }), failed.withValue({ value in
                            guard !value else { return false }
                            value = true
                            return true
                        }) {
                        throw AgentWorkflowError("Lost bootstrap verification reply")
                    }
                    return result
                }
            } operation: {
                let raced = TmuxService(tmuxPath: "/opt/homebrew/bin/tmux", socketPath: socket)
                let placement = OrbieSessionPlacement(hostID: host, tmux: raced)
                await #expect(throws: (any Error).self) { try await placement.associate(original.identity, anchor: nil) }
            }
            #expect(failed.value)
            #expect(try await linkedPaneLocations(tmux).map(\.paneId) == [source.paneId])
        }
    }

    @Test(arguments: [false, true])
    func savedOrbitersWithoutAMainBindingEstablishOneOwnedSession(concurrentLaunch: Bool) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                let ordinary = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40)
                var original: [WorkspacePaneIdentity] = []
                var records: [OrbiterRecord] = []
                var pids: [String: String] = [:]
                for name in ["Expert", "Reviewer"] {
                    let created = try await tmux.createSession(baseName: name, width: 120, height: 40)
                    let source = try await tmux.captureWorkspacePane(target: created.paneId)
                    original.append(source.identity)
                    records.append(OrbiterRecord(bot: OrbiterBot(), agentID: .init(hostID: f.hostID, paneID: source.identity.paneID), pane: source.identity))
                    pids[created.paneId] = try await tmux.runTmuxCommand(["display-message", "-p", "-t", created.paneId, "#{pane_pid}"]).stdoutString
                }
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: records))
                let coordinator = makeCoordinator(f, socket: socket)
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                coordinator.orbieSessionPlacement = placement
                coordinator.orbiters = await f.orbiters()
                let grouping = Task { await coordinator.refreshOrbieSessionPlacement() }
                let creation = concurrentLaunch ? Task { try await self.launchTestRole(placement, tmux: tmux, token: UUID()) } : nil
                await grouping.value
                let created = try await creation?.value
                #expect(coordinator.orbieSessionPlacementIssue == nil && coordinator.orbie == nil)
                let destination = try #require(try await placement.destination(anchor: nil))
                let final = try await linkedPaneLocations(tmux)
                for identity in original {
                    let moved = try #require(final.first { $0.workspaceIdentity?.isSamePane(as: identity) == true })
                    #expect(moved.workspaceIdentity?.isSameSession(as: destination.identity) == true)
                    let pid = try await tmux.runTmuxCommand(["display-message", "-p", "-t", moved.paneId, "#{pane_pid}"])
                    #expect(pid.stdoutString == pids[moved.paneId])
                }
                #expect(created == nil || created?.isSameSession(as: destination.identity) == true)
                #expect(final.filter { $0.workspaceIdentity?.isSameSession(as: destination.identity) == true }.count == (concurrentLaunch ? 3 : 2))
                let retained = try await tmux.captureWorkspacePane(target: ordinary.paneId)
                #expect(retained.info.sessionName == "Orbie")
                await coordinator.refreshOrbieSessionPlacement()
                let marked = try await tmux.runTmuxCommand(["list-sessions", "-F", "#{\(OrbieSessionPlacement.ownerOption)}"])
                #expect(marked.stdoutString.split(separator: "\n").filter { $0 == Substring(f.hostID.uuidString) }.count == 1)
                await coordinator.orbiters?.shutdown()
                coordinator.orbiters = nil
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test
    func noLiveRolesDoNotCreateAnEmptySharedSession() async throws {
        try await withTmux { tmux, host, _ in
            let ordinary = try await tmux.createSession(baseName: "project", width: 120, height: 40)
            let placement = OrbieSessionPlacement(hostID: host, tmux: tmux)
            try await placement.consolidate([], anchor: nil)
            try await placement.consolidate([.init(hostID: host, paneID: UUID())], anchor: nil)
            #expect(try await placement.destination(anchor: nil) == nil)
            #expect(await tmux.refreshPanes().map(\.paneId) == [ordinary.paneId])
        }
    }

    @Test(arguments: [false, true])
    func linkedMainWindowUsesTheOriginalPersistentSession(marked: Bool) async throws {
        try await withTmux { tmux, host, _ in
            let placement = OrbieSessionPlacement(hostID: host, tmux: tmux)
            let main = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40, sessionOptions: marked ? placement.sessionOptions : [:])
            let anchor = try await tmux.captureWorkspacePane(target: main.paneId)
            let ordinary = try await tmux.createSession(baseName: "A-project", width: 120, height: 40)
            let linked = try await tmux.runTmuxCommand(["link-window", "-s", main.paneId, "-t", TmuxService.sessionTarget(ordinary.sessionName)])
            try #require(linked.isSuccess)
            _ = await tmux.refreshPanes()
            #expect(tmux.panes.first { $0.paneId == main.paneId }?.sessionName == ordinary.sessionName)
            let destination = try #require(try await placement.destination(anchor: anchor.identity))
            #expect(destination.identity.sessionID == anchor.identity.sessionID && destination.name == main.sessionName)
            let created = try await launchTestRole(placement, tmux: tmux, token: UUID())
            #expect(created.sessionID == anchor.identity.sessionID)
            let marker = try await tmux.runTmuxCommand(["show-options", "-v", "-q", "-t", TmuxService.sessionTarget(ordinary.sessionName), OrbieSessionPlacement.ownerOption])
            #expect(marker.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            let renamed = try await tmux.runTmuxCommand(["rename-session", "-t", TmuxService.sessionTarget(main.sessionName), "Renamed Orbie"])
            try #require(renamed.isSuccess)
            let next = try await placement.destination(anchor: anchor.identity)
            #expect(next?.identity.sessionID == anchor.identity.sessionID && next?.name == "Renamed Orbie")
            let routes = try await linkedPaneLocations(tmux).filter { $0.paneId == main.paneId }
            #expect(Set(routes.map(\.sessionName)) == ["Renamed Orbie", ordinary.sessionName])
        }
    }

    @Test
    func firstCreationVerificationDoesNotAdoptALinkedProjectRoute() async throws {
        try await withTmux { tmux, host, _ in
            let ordinary = try await tmux.createSession(baseName: "A-project", width: 120, height: 40)
            let placement = OrbieSessionPlacement(hostID: host, tmux: tmux)
            let role = try await placement.launch(anchor: nil) { _ in
                let created = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40, sessionOptions: placement.sessionOptions)
                let linked = try await tmux.runTmuxCommand(["link-window", "-s", created.paneId, "-t", TmuxService.sessionTarget(ordinary.sessionName)])
                try #require(linked.isSuccess)
                return .init(paneID: created.paneId, scope: .init(hostID: host, serverID: created.serverID), pluginID: "codex")
            }
            let destination = try #require(try await placement.destination(anchor: nil))
            #expect(role.sessionID == destination.identity.sessionID && destination.name == "Orbie")
            let marker = try await tmux.runTmuxCommand(["show-options", "-v", "-q", "-t", TmuxService.sessionTarget(ordinary.sessionName), OrbieSessionPlacement.ownerOption])
            #expect(marker.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @Test
    func aLiveBindingRouteCannotReplaceTheSavedSessionAnchor() async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                let main = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40)
                let anchor = try await tmux.captureWorkspacePane(target: main.paneId)
                _ = try f.create(UUID(), pluginID: "codex", title: "Orbie", directory: f.root.path)
                f.observations[0].workspacePane = anchor.identity
                f.observations[0].paneID = main.paneId
                let orbie = OrbieService(store: .init(paths: f.paths, hostID: f.hostID), interaction: f.interaction, launch: { _ in anchor.identity }, locateCreation: { _ in nil })
                await orbie.refresh()
                try await orbie.create(pluginID: "codex", providerID: nil)
                let ordinary = try await tmux.createSession(baseName: "A-project", width: 120, height: 40)
                let linked = try await tmux.runTmuxCommand(["link-window", "-s", main.paneId, "-t", TmuxService.sessionTarget(ordinary.sessionName)])
                try #require(linked.isSuccess)
                let projectRoute = try #require(try await linkedPaneLocations(tmux).first { $0.paneId == main.paneId && $0.sessionName == ordinary.sessionName })
                f.observations[0].workspacePane = try #require(projectRoute.workspaceIdentity)
                await orbie.refresh()
                #expect(orbie.record?.binding?.workspacePane.sessionID != anchor.identity.sessionID)
                let coordinator = makeCoordinator(f, socket: socket)
                coordinator.orbie = orbie
                #expect(coordinator.orbieSessionAnchor?.sessionID == anchor.identity.sessionID)
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let destination = try await placement.destination(anchor: coordinator.orbieSessionAnchor)
                #expect(destination?.identity.sessionID == anchor.identity.sessionID && destination?.name == main.sessionName)
                coordinator.orbie = nil
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: ["in-flight", "failed", "unparseable"])
    func groupingRequiresACompletedSuccessfulPaneRead(mode: String) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            let (gate, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            do {
                var records: [OrbiterRecord] = []
                for name in ["Expert", "Reviewer", "Legacy"] {
                    let created = try await tmux.createSession(baseName: name, width: 120, height: 40)
                    let source = try await tmux.captureWorkspacePane(target: created.paneId)
                    records.append(OrbiterRecord(bot: name == "Legacy" ? nil : OrbiterBot(), agentID: .init(hostID: f.hostID, paneID: source.identity.paneID), pane: source.identity))
                }
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: records))
                let firstRead = LockIsolated(false), failing = LockIsolated(mode != "in-flight")
                let paneFormat = TmuxService.paneListFormat
                let runner = ProcessRunner.liveValue
                try await withDependencies {
                    $0[ProcessRunner.self].run = { executable, arguments, environment, timeout in
                        if arguments.contains("list-panes"), arguments.contains(paneFormat) {
                            if failing.value {
                                return .init(exitCode: mode == "failed" ? 1 : 0, stdout: Data("unparseable".utf8), stderr: Data("Temporary read failure".utf8))
                            }
                            if
                                mode == "in-flight", firstRead.withValue({ value in
                                    guard !value else { return false }
                                    value = true
                                    return true
                                }) {
                                let result = try await runner.run(executable, arguments, environment, timeout)
                                for await _ in gate { }
                                return result
                            }
                        }
                        return try await runner.run(executable, arguments, environment, timeout)
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.orbieSessionPlacement = OrbieSessionPlacement(hostID: f.hostID, tmux: coordinator.tmuxService)
                    coordinator.orbiters = await f.orbiters()
                    if mode == "in-flight" {
                        let refresh = Task { await coordinator.tmuxService.refreshPanes() }
                        for _ in 0..<200 where !firstRead.value {
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        try #require(firstRead.value)
                        var finished = false
                        let grouping = Task {
                            await coordinator.refreshOrbieSessionPlacement()
                            finished = true
                        }
                        try await Task.sleep(for: .milliseconds(100))
                        #expect(!finished)
                        release.finish()
                        _ = await refresh.value
                        await grouping.value
                    } else {
                        await coordinator.refreshOrbieSessionPlacement()
                        #expect(coordinator.orbieSessionPlacementIssue != nil)
                        let beforeRetry = try await withDependencies {
                            $0[ProcessRunner.self] = runner
                        } operation: {
                            try await self.linkedPaneLocations(tmux)
                        }
                        #expect(Set(beforeRetry.map(\.sessionName)) == ["Expert", "Reviewer", "Legacy"])
                        failing.setValue(false)
                        await coordinator.refreshOrbieSessionPlacement()
                    }
                    #expect(coordinator.orbieSessionPlacementIssue == nil)
                    let final = try await linkedPaneLocations(tmux)
                    #expect(Set(final.compactMap { $0.workspaceIdentity?.sessionID }).count == 2)
                    let legacy = try #require(records.last?.pane)
                    #expect(final.first { $0.workspaceIdentity?.paneID == legacy.paneID }?.workspaceIdentity?.sessionID == legacy.sessionID)
                    #expect(Set(final.compactMap { $0.workspaceIdentity?.paneID }) == Set(records.compactMap { $0.agentID?.paneID }))
                    await coordinator.orbiters?.shutdown()
                    coordinator.orbiters = nil
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: ["unchanged", "process", "conversation", "inspection", "after-move", "after-refresh-process", "after-refresh-conversation"])
    func associationRevalidatesTheActualAgentBeforeMovingAndSaving(change: String) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                let source = try await tmux.createSession(baseName: "project", width: 120, height: 40)
                let original = try await tmux.captureWorkspacePane(target: source.paneId)
                _ = try f.create(UUID(), pluginID: "codex", title: "Selected A", directory: f.root.path)
                f.observations[0].paneID = source.paneId
                f.observations[0].workspacePane = original.identity
                f.beforeScan = { [weak f] in
                    let current = try await tmux.captureWorkspacePane(target: source.paneId)
                    f?.observations[0].workspacePane = current.identity
                }
                let changed = LockIsolated(false)
                let moved = LockIsolated(false)
                let paneFormat = TmuxService.paneListFormat
                let runner = ProcessRunner.liveValue
                try await withDependencies {
                    $0[ProcessRunner.self].run = { executable, arguments, environment, timeout in
                        let isMove = arguments.contains("if-shell") && arguments.contains(where: { $0.contains("move-window") })
                        let isBoundary: Bool
                        if change.hasPrefix("after-refresh") {
                            isBoundary = moved.value && arguments.contains("list-panes") && arguments.contains(paneFormat)
                        } else {
                            isBoundary = change == "after-move" ? isMove : arguments.contains(where: { $0.contains("new-session") })
                        }
                        let result = try await runner.run(executable, arguments, environment, timeout)
                        if isMove {
                            moved.setValue(true)
                        }
                        if
                            isBoundary, changed.withValue({ value in
                                guard !value else { return false }
                                value = true
                                return true
                            }) {
                            await MainActor.run {
                                if change == "process" || change == "after-refresh-process" {
                                    f.observations[0].processID += 1
                                    f.observations[0].processRuntimeID += ":replacement"
                                }
                                if change == "process" || change == "conversation" || change == "after-move" || change.hasPrefix("after-refresh") {
                                    f.observations[0].conversationID = UUID().uuidString
                                } else if change == "inspection" {
                                    f.inspectReply = { current in
                                        var replacement = current
                                        replacement.conversationID = UUID().uuidString
                                        return replacement
                                    }
                                }
                            }
                        }
                        return result
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.orbie = await f.orbie()
                    await coordinator.orbie?.setEnabled(true)
                    coordinator.orbieSessionPlacement = OrbieSessionPlacement(hostID: f.hostID, tmux: coordinator.tmuxService)
                    coordinator.setupOrbiters(hostID: f.hostID, paths: f.paths, interaction: f.interaction)
                    let service = try #require(coordinator.orbiters)
                    await service.refresh()
                    let candidate = try #require(service.instances.first)
                    if change == "unchanged" {
                        let id = try await service.associate(candidate)
                        let record = try #require(service.record(forChatID: id))
                        #expect(record.binding?.matchesBinding(candidate) == true)
                        #expect(record.pane?.sessionID != original.identity.sessionID)
                    } else {
                        await #expect(throws: (any Error).self) { try await service.associate(candidate) }
                        #expect(service.agents.isEmpty)
                        #expect(try await OrbiterStore(paths: f.paths, hostID: f.hostID).load().agents.isEmpty)
                        let after = try await tmux.captureWorkspacePane(target: source.paneId)
                        if change != "after-move", !change.hasPrefix("after-refresh") {
                            #expect(after.identity == original.identity)
                        }
                        #expect(try await linkedPaneLocations(tmux).count == 1)
                    }
                    #expect(changed.value)
                    await service.shutdown()
                    coordinator.orbiters = nil
                    coordinator.orbie = nil
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: [false, true])
    func unrelatedLinkedOrbiterDoesNotBlockOriginalPaneResume(busy: Bool) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let shared = try await launchTestRole(placement, tmux: tmux, token: UUID())
                let source: PaneInfo
                if busy {
                    let work = try await tmux.createSession(baseName: "work", width: 120, height: 40)
                    source = try await tmux.captureWorkspacePane(target: work.paneId).info
                    let running = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", work.paneId, "/bin/sleep", "60"])
                    try #require(running.isSuccess)
                } else {
                    source = try #require(tmux.panes.first { $0.workspaceIdentity?.isSamePane(as: shared) == true })
                }
                let original = try #require(source.workspaceIdentity)
                let legacy = try await tmux.createSession(baseName: "legacy", width: 120, height: 40)
                let other = try await tmux.createSession(baseName: "project", width: 120, height: 40)
                let old = try await tmux.captureWorkspacePane(target: legacy.paneId)
                let linked = try await tmux.runTmuxCommand(["link-window", "-s", legacy.paneId, "-t", TmuxService.sessionTarget(other.sessionName)])
                try #require(linked.isSuccess)
                let oldRecord = OrbiterRecord(bot: OrbiterBot(), agentID: .init(hostID: f.hostID, paneID: old.identity.paneID), pane: old.identity)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [oldRecord]))
                let marker = f.root.appendingPathComponent("resumed")
                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nif [ \"$1\" != resume ]; then exit 0; fi\nprintf 'resumed\\n' >> \(marker.path.posixSingleQuoted)\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.orbiters = await f.orbiters()
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: f.root, stateDir: f.root, appVersion: "test", settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)), marketplaceSource: f.root))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let id = AgentID(hostID: f.hostID, paneID: original.paneID)
                    let descriptor = AgentResumeDescriptor(pluginID: "codex", sessionID: UUID().uuidString, projectPath: f.root.path, configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path)
                    try await recovery.capture(id, descriptor: descriptor, invalidated: false)
                    if busy {
                        let before = try await linkedPaneLocations(tmux)
                        let process = try await tmux.runTmuxCommand(["display-message", "-p", "-t", source.paneId, "#{pane_pid}"])
                        await #expect(throws: AgentWorkflowError.self) { try await recovery.restore(id) }
                        #expect(!FileManager.default.fileExists(atPath: marker.path))
                        #expect(try await recovery.entry(id)?.intent?.attempted == false)
                        let after = try await linkedPaneLocations(tmux)
                        #expect(Set(before.map(\.target)) == Set(after.map(\.target)))
                        #expect(after.first { $0.paneId == source.paneId }?.workspaceIdentity == original)
                        let retained = try await tmux.runTmuxCommand(["display-message", "-p", "-t", source.paneId, "#{pane_pid}"])
                        #expect(retained.stdoutString == process.stdoutString)
                        let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", source.paneId, "/bin/zsh", "-f"])
                        try #require(stopped.isSuccess)
                        for _ in 0..<100 {
                            do {
                                _ = try await coordinator.tmuxService.stoppedRoleSnapshot(source)
                                break
                            } catch { try await Task.sleep(for: .milliseconds(10)) }
                        }
                    }
                    await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(id) }
                    for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    #expect(try String(contentsOf: marker, encoding: .utf8) == "resumed\n")
                    #expect(coordinator.orbieSessionPlacementIssue?.contains("linked") == true)
                    let after = try await tmux.captureWorkspacePane(target: source.paneId)
                    #expect(after.identity.isSamePane(as: original) && after.identity.isSameSession(as: shared))
                    #expect(try await recovery.entry(id)?.intent?.pane == after.identity)
                    let links = try await linkedPaneLocations(tmux).filter { $0.workspaceIdentity?.paneID == old.identity.paneID }
                    #expect(Set(links.map(\.sessionName)) == [legacy.sessionName, other.sessionName])
                    await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(id) }
                    #expect(try String(contentsOf: marker, encoding: .utf8) == "resumed\n")
                    await registry.disable("codex")
                    await coordinator.orbiters?.shutdown()
                    coordinator.orbiters = nil
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: [false, true])
    func lostCreationReceiptRequiresUniqueSessionOwnership(marked: Bool) async throws {
        try await withTmux { tmux, _, _ in
            let f = try await AgentInteractionTestSupport()
            do {
                var createdIdentity: WorkspacePaneIdentity?
                var launches = 0
                let service = OrbieService(store: .init(paths: f.paths, hostID: f.hostID), interaction: f.interaction, launch: { intent in
                    launches += 1
                    let options = marked ? [OrbieSessionPlacement.ownerOption: f.hostID.uuidString] : [:]
                    let created = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40, creationID: intent.id, sessionOptions: options)
                    let current = try await tmux.captureWorkspacePane(target: created.paneId)
                    createdIdentity = current.identity
                    _ = try f.create(intent.id, pluginID: intent.pluginID, title: "Orbie", directory: intent.directory)
                    f.observations[0].workspacePane = current.identity
                    f.observations[0].paneID = created.paneId
                    let project = try await tmux.createSession(baseName: "A-project", width: 120, height: 40)
                    try #require(try await tmux.runTmuxCommand(["link-window", "-s", created.paneId, "-t", TmuxService.sessionTarget(project.sessionName)]).isSuccess)
                    throw AgentWorkflowError("Lost creation reply")
                }, locateCreation: { id in
                    let result = try await tmux.runTmuxCommand(["list-panes", "-a", "-F", OrbieCreationEvidence.format])
                    try #require(result.isSuccess)
                    return try OrbieCreationEvidence.locate(id, output: result.stdoutString, hostID: f.hostID)
                })
                await service.refresh()
                await #expect(throws: AgentWorkflowError.self) { try await service.create(pluginID: "codex", providerID: nil) }
                let token = try #require(service.record?.creation?.id)
                #expect(service.record?.creation?.pane == nil)
                let original = try #require(createdIdentity)
                let result = try await tmux.runTmuxCommand(["list-panes", "-a", "-F", OrbieCreationEvidence.format])
                let lines = result.stdoutString.split(separator: "\n").map(String.init)
                // The linked project sorts first in tmux; neither row order is authority.
                for rows in [lines, lines.reversed().map { $0 }] {
                    let output = rows.joined(separator: "\n")
                    if marked {
                        #expect(try OrbieCreationEvidence.locate(token, output: output, hostID: f.hostID) == original)
                    } else {
                        #expect(throws: AgentWorkflowError.self) { try OrbieCreationEvidence.locate(token, output: output, hostID: f.hostID) }
                    }
                }
                await service.refresh()
                if marked {
                    #expect(service.record?.creation?.pane == original)
                    #expect(service.instance?.workspacePane == original)
                    let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                    #expect(try await placement.destination(anchor: service.record?.creation?.pane)?.identity.sessionID == original.sessionID)
                } else {
                    #expect(service.record?.creation?.pane == nil && service.record?.binding == nil)
                    #expect(service.issue != nil)
                }
                let persisted = try await OrbieStore(paths: f.paths, hostID: f.hostID).load()
                #expect(persisted.creation == service.record?.creation && persisted.binding == service.record?.binding)
                await #expect(throws: AgentWorkflowError.self) { try await service.create(pluginID: "codex", providerID: nil) }
                #expect(launches == 1 && service.record?.creation?.id == token)
                let projectOwner = try await tmux.runTmuxCommand(["display-message", "-p", "-t", TmuxService.sessionTarget("A-project"), "#{\(OrbieSessionPlacement.ownerOption)}"])
                #expect(projectOwner.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                let duplicate = try await tmux.createSession(baseName: "duplicate-token", width: 120, height: 40, creationID: token)
                let duplicates = try await tmux.runTmuxCommand(["list-panes", "-a", "-F", OrbieCreationEvidence.format])
                #expect(throws: AgentWorkflowError.self) { try OrbieCreationEvidence.locate(token, output: duplicates.stdoutString, hostID: f.hostID) }
                #expect(duplicate.sessionName == "duplicate-token")
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test
    func workspaceRebuildRetainsAnOrbiterOnlyCustomSharedSession() async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                let created = try await tmux.createSession(baseName: "TeamRoom", width: 120, height: 40, sessionOptions: [OrbieSessionPlacement.ownerOption: f.hostID.uuidString])
                let original = try await tmux.captureWorkspacePane(target: created.paneId)
                let record = OrbiterRecord(agentID: .init(hostID: f.hostID, paneID: original.identity.paneID), pane: original.identity)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [record]))
                let recovery = WorkspaceTmuxRecovery(run: { args in try await tmux.runTmuxCommand(args) }, shell: { ("exec /bin/sh", []) }, system: .liveValue)
                let captured = try await recovery.capture()
                #expect(captured.sessions.first?.orbieHostID == f.hostID)
                let journal = f.root.appendingPathComponent("Recovery")
                _ = try await WorkspaceRecoveryStore.diskBacked(directory: journal).save(.init(hostID: f.hostID, bootID: "before", serverID: captured.serverID, sessions: captured.sessions))
                let saved = try #require(try await WorkspaceRecoveryStore.diskBacked(directory: journal).load())
                try #require(try await tmux.runTmuxCommand(["kill-server"]).isSuccess)
                let restored = try await recovery.restore(saved.sessions)
                try #require(restored.failures.isEmpty)
                let session = try #require(restored.state.sessions.first)
                #expect(session.name == "TeamRoom" && session.id == original.identity.sessionID && session.orbieHostID == f.hostID)
                #expect(session.windows.first?.id == original.identity.windowID)
                #expect(session.windows.first?.panes.first?.id == original.identity.paneID)
                let runtime = try #require(session.windows.first?.panes.first?.runtimeID)
                let process = try await tmux.runTmuxCommand(["display-message", "-p", "-t", runtime, "#{pane_pid}"])
                let coordinator = makeCoordinator(f, socket: socket)
                coordinator.orbieSessionPlacement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                coordinator.orbiters = await f.orbiters()
                for _ in 0..<2 {
                    await coordinator.refreshOrbieSessionPlacement()
                    #expect(coordinator.orbieSessionPlacementIssue == nil && coordinator.orbie == nil)
                    let panes = try await linkedPaneLocations(tmux)
                    #expect(panes.count == 1 && panes.first?.sessionName == "TeamRoom")
                    #expect(panes.first?.workspaceIdentity?.sessionID == original.identity.sessionID)
                }
                // An interrupted restore must also repair metadata on an already complete session.
                try #require(try await tmux.runTmuxCommand(["set-option", "-u", "-t", session.runtimeID, OrbieSessionPlacement.ownerOption]).isSuccess)
                let retry = try await recovery.restore(saved.sessions)
                #expect(retry.failures.isEmpty && retry.createdPaneIDs.isEmpty)
                #expect(retry.state.sessions.first?.orbieHostID == f.hostID)
                await coordinator.refreshOrbieSessionPlacement()
                let final = try await tmux.runTmuxCommand(["display-message", "-p", "-t", runtime, "#{pane_pid}"])
                #expect(final.stdoutString == process.stdoutString)
                #expect(try await recovery.capture().sessions.map(\.name) == ["TeamRoom"])
                await coordinator.orbiters?.shutdown()
                coordinator.orbiters = nil
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    private func makeCoordinator(_ f: AgentInteractionTestSupport, socket: String) -> AppCoordinator {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/opt/homebrew/bin/tmux"
            settings.tmuxSocket = socket
            let coordinator = AppCoordinator(settings: settings)
            coordinator.agentRuntimeCatalog = f.catalog
            coordinator.agentMessages = f.interaction
            return coordinator
        }
    }

    private func linkedPaneLocations(_ tmux: TmuxService) async throws -> [PaneInfo] {
        let result = try await tmux.runTmuxCommand(["list-panes", "-a", "-F", TmuxService.paneListFormat])
        try #require(result.isSuccess)
        return result.stdoutString.split(separator: "\n").compactMap { PaneInfo(fromTmuxOutput: String($0)) }
    }

    private func launchTestRole(_ placement: OrbieSessionPlacement, tmux: TmuxService, token: UUID) async throws -> WorkspacePaneIdentity {
        try await placement.launch(anchor: nil) { session in
            if let session {
                let id = try await tmux.newWindow(sessionName: session.name, expectedWorkspacePane: session.identity, creationID: token)
                return .init(paneID: id, scope: .init(hostID: placement.hostID, serverID: session.identity.serverID), pluginID: "codex")
            }
            let created = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40, creationID: token, sessionOptions: placement.sessionOptions)
            return .init(paneID: created.paneId, scope: .init(hostID: placement.hostID, serverID: created.serverID), pluginID: "codex")
        }
    }

    @Test
    func aReusedDestinationNameDoesNotMoveTheRole() async throws {
        try await withTmux { tmux, _, _ in
            let main = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40)
            let source = try await tmux.createSession(baseName: "project", width: 120, height: 40)
            let anchor = try await tmux.captureWorkspacePane(target: main.paneId)
            let original = try await tmux.captureWorkspacePane(target: source.paneId)
            let destination = AgentWorkflowAgentCreation.Session(name: main.sessionName, identity: anchor.identity, directory: anchor.info.currentPath)
            try await tmux.killSession(main.sessionName)
            _ = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40)
            await #expect(throws: (any Error).self) { try await tmux.moveRolePane(original.identity, to: destination) }
            let after = try await tmux.captureWorkspacePane(target: source.paneId)
            #expect(after.identity == original.identity)
        }
    }

    @Test
    func targetedForkRecognizesConcurrentRoomOwnershipBeforeCreation() async throws {
        try await withTmux { tmux, host, _ in
            let placement = OrbieSessionPlacement(hostID: host, tmux: tmux)
            let project = try await tmux.createSession(baseName: "project", width: 120, height: 40)
            let source = try await tmux.captureWorkspacePane(target: project.paneId)
            _ = try await launchTestRole(placement, tmux: tmux, token: UUID())
            await #expect(throws: OrbieSessionPlacement.NotStarted.self) {
                try await tmux.createSession(
                    baseName: "Orbie", width: 120, height: 40, creationID: UUID(), sessionOptions: placement.sessionOptions,
                    expectedSourcePaneID: project.paneId, expectedSourceIdentity: source.identity
                )
            }
            #expect(try await tmux.readWorkspacePanes().count == 2)
        }
    }

    @Test(arguments: ["missing", "mixed", "truncated", "failed"])
    func ambiguousTmuxReplyDoesNotAuthorizeAnotherFork(reply: String) async {
        let identity = WorkspacePaneIdentity(serverID: "123:456", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        await withDependencies {
            $0[ProcessRunner.self].run = { _, _, _, _ in
                let marker = WorkspaceTerminalInputGuard.rejection
                let output = switch reply {
                case "missing": ""
                case "mixed": "123:456\u{1f}%42\n" + marker
                default: marker
                }
                return .init(exitCode: reply == "failed" ? 1 : 0, stdout: Data(output.utf8), stderr: Data(), outputTruncated: reply == "truncated")
            }
        } operation: {
            let tmux = TmuxService(tmuxPath: "/test/tmux")
            await #expect(throws: TmuxError.self) {
                try await tmux.newWindow(
                    sessionName: "Orbie", expectedWorkspacePane: identity,
                    expectedSourcePaneID: "%1", expectedSourceIdentity: identity, creationID: UUID()
                )
            }
        }
    }

    @Test
    func targetedForkCanRetryAfterDestinationRenamedBeforeCreation() async throws {
        try await withTmux { tmux, host, _ in
            let placement = OrbieSessionPlacement(hostID: host, tmux: tmux)
            let main = try await launchTestRole(placement, tmux: tmux, token: UUID())
            let project = try await tmux.createSession(baseName: "project", width: 120, height: 40)
            let source = try await tmux.captureWorkspacePane(target: project.paneId)
            let token = UUID()
            func launch(rename: Bool) async throws -> WorkspacePaneIdentity {
                try await placement.launch(anchor: main) { session in
                    let target = try #require(session)
                    if rename {
                        let result = try await tmux.runTmuxCommand(["rename-session", "-t", TmuxService.sessionTarget(target.name), "renamed"])
                        try #require(result.isSuccess)
                    }
                    let pane = try await tmux.newWindow(
                        sessionName: target.name, expectedWorkspacePane: target.identity,
                        expectedSourcePaneID: project.paneId, expectedSourceIdentity: source.identity, creationID: token
                    )
                    return .init(paneID: pane, scope: .init(hostID: host, serverID: target.identity.serverID), pluginID: "codex")
                }
            }
            await #expect(throws: OrbieSessionPlacement.NotStarted.self) { try await launch(rename: true) }
            #expect(try await tmux.readWorkspacePanes().count == 2)
            func locate() async throws -> WorkspacePaneIdentity? {
                let tokens = try await tmux.runTmuxCommand(["list-panes", "-a", "-F", OrbieCreationEvidence.format])
                try #require(tokens.isSuccess)
                return try OrbieCreationEvidence.locate(token, output: tokens.stdoutString, hostID: host)
            }
            #expect(try await locate() == nil)
            let child = try await launch(rename: false)
            #expect(child.isSameSession(as: main))
            #expect(try await locate() == child)
            #expect(try await tmux.readWorkspacePanes().count == 3)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func forkLaunchChecksItsSourceAcrossSessionBoundaries(newRoom: Bool, replacedSource: Bool) async throws {
        try await withTmux { tmux, _, _ in
            let source = try await tmux.createSession(baseName: "project", width: 120, height: 40)
            let original = try await tmux.captureWorkspacePane(target: source.paneId)
            let destination: (info: PaneInfo, identity: WorkspacePaneIdentity)?
            if newRoom {
                destination = nil
            } else {
                let created = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40)
                destination = try await tmux.captureWorkspacePane(target: created.paneId)
            }
            if replacedSource {
                _ = try await tmux.runTmuxCommand(["set-option", "-p", "-t", source.paneId, WorkspaceTmuxRecovery.paneKey, UUID().uuidString])
            }
            let before = await tmux.refreshPanes()
            func launch(token: UUID? = nil) async throws -> String {
                if let destination {
                    return try await tmux.newWindow(
                        sessionName: destination.info.sessionName, expectedWorkspacePane: destination.identity,
                        expectedSourcePaneID: source.paneId, expectedSourceIdentity: original.identity, creationID: token
                    )
                }
                return try await tmux.createSession(
                    baseName: "Orbie", width: 120, height: 40, creationID: token,
                    expectedSourcePaneID: source.paneId, expectedSourceIdentity: original.identity
                ).paneId
            }
            if replacedSource {
                await #expect(throws: TmuxError.self) { try await launch() }
                await #expect(throws: OrbieSessionPlacement.NotStarted.self) { try await launch(token: UUID()) }
                let after = await tmux.refreshPanes()
                #expect(after.count == before.count)
            } else {
                let id = try await launch()
                let current = try await tmux.captureWorkspacePane(target: id)
                #expect(current.info.sessionName == "Orbie")
                let retained = try await tmux.captureWorkspacePane(target: source.paneId)
                #expect(retained.identity == original.identity)
            }
        }
    }

    @Test(arguments: [false, true])
    func aConcurrentSplitOrMoveCannotCarryAnUnrelatedPane(moveSource: Bool) async throws {
        try await withTmux { tmux, _, socket in
            let main = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40)
            let source = try await tmux.createSession(baseName: "project", width: 120, height: 40)
            let other = try await tmux.newWindow(sessionName: source.sessionName)
            let anchor = try await tmux.captureWorkspacePane(target: main.paneId)
            let original = try await tmux.captureWorkspacePane(target: source.paneId)
            let destination = AgentWorkflowAgentCreation.Session(name: main.sessionName, identity: anchor.identity, directory: anchor.info.currentPath)
            let changed = LockIsolated(false)
            let runner = ProcessRunner.liveValue
            try await withDependencies {
                $0[ProcessRunner.self].run = { executable, arguments, environment, input in
                    if
                        arguments.contains("if-shell"), arguments.contains(where: { $0.contains("move-window") }), changed.withValue({ value in
                            guard !value else { return false }
                            value = true
                            return true
                        }) {
                        let split = try await runner.run(executable, ["-S", socket, "split-window", "-d", "-t", source.paneId], nil, nil)
                        guard split.isSuccess else { throw TmuxError.commandFailed(message: split.stderrString) }
                        if moveSource {
                            let moved = try await runner.run(executable, ["-S", socket, "join-pane", "-d", "-s", source.paneId, "-t", other], nil, nil)
                            guard moved.isSuccess else { throw TmuxError.commandFailed(message: moved.stderrString) }
                        }
                    }
                    return try await runner.run(executable, arguments, environment, input)
                }
            } operation: {
                let raced = TmuxService(tmuxPath: "/opt/homebrew/bin/tmux", socketPath: socket)
                await #expect(throws: (any Error).self) { try await raced.moveRolePane(original.identity, to: destination) }
            }
            #expect(changed.value)
            let panes = await tmux.refreshPanes()
            #expect(panes.filter { $0.sessionName == main.sessionName }.count == 1)
            #expect(panes.filter { $0.sessionName == source.sessionName }.count == 3)
        }
    }

    @Test
    func aLinkedRoleWindowIsNotTakenFromAnotherSession() async throws {
        try await withTmux { tmux, host, _ in
            let main = try await tmux.createSession(baseName: "Orbie", width: 120, height: 40)
            let source = try await tmux.createSession(baseName: "project", width: 120, height: 40)
            let other = try await tmux.createSession(baseName: "other", width: 120, height: 40)
            let original = try await tmux.captureWorkspacePane(target: source.paneId)
            let anchor = try await tmux.captureWorkspacePane(target: main.paneId)
            let linked = try await tmux.runTmuxCommand(["link-window", "-s", source.paneId, "-t", TmuxService.sessionTarget(other.sessionName)])
            try #require(linked.isSuccess, Comment(rawValue: linked.stderrString))
            let placement = OrbieSessionPlacement(hostID: host, tmux: tmux)
            await #expect(throws: (any Error).self) { try await placement.consolidate([.init(hostID: host, paneID: original.identity.paneID)], anchor: anchor.identity) }
            let panes = await tmux.refreshPanes()
            #expect(panes.filter { $0.sessionName == main.sessionName }.count == 1)
        }
    }

    @Test(arguments: [false, true])
    func restoredOwnershipCannotBeOverwrittenByAnInFlightRoleClaim(adopting: Bool) async throws {
        try await withTmux { tmux, host, socket in
            let source = try await tmux.createSession(baseName: "legacy", width: 120, height: 40)
            let anchor = try await tmux.captureWorkspacePane(target: source.paneId)
            let token = UUID()
            let changed = LockIsolated(false)
            let restoredID = UUID()
            let runner = ProcessRunner.liveValue
            try await withDependencies {
                $0[ProcessRunner.self].run = { executable, arguments, environment, timeout in
                    if arguments.contains(where: { $0.contains("ctrlx-orbie-session-ownership-conflict") }), !changed.value {
                        changed.setValue(true)
                        let restore = try await runner.run(executable, [
                            "-S", socket, "new-session", "-d", "-s", "TeamRoom", "/bin/cat", ";",
                            "set-option", "-t", "=TeamRoom:", WorkspaceTmuxRecovery.sessionKey, restoredID.uuidString, ";",
                            "set-option", "-t", "=TeamRoom:", OrbieSessionPlacement.ownerOption, host.uuidString,
                        ], environment, timeout)
                        guard restore.isSuccess else { throw TmuxError.commandFailed(message: restore.stderrString) }
                    }
                    return try await runner.run(executable, arguments, environment, timeout)
                }
            } operation: {
                let raced = TmuxService(tmuxPath: "/opt/homebrew/bin/tmux", socketPath: socket)
                let placement = OrbieSessionPlacement(hostID: host, tmux: raced)
                if adopting {
                    await #expect(throws: (any Error).self) { try await placement.destination(anchor: anchor.identity) }
                } else {
                    await #expect(throws: (any Error).self) { try await self.launchTestRole(placement, tmux: raced, token: token) }
                }
                let next = try await self.launchTestRole(placement, tmux: raced, token: UUID())
                #expect(next.sessionID == restoredID)
            }
            #expect(changed.value)
            let sessions = try await tmux.runTmuxCommand(["list-sessions", "-F", "#{session_name}|#{\(OrbieSessionPlacement.ownerOption)}"])
            #expect(Set(sessions.stdoutString.split(separator: "\n").map(String.init)) == ["TeamRoom|\(host.uuidString)", "legacy|"])
            let tokens = try await tmux.runTmuxCommand(["list-panes", "-a", "-F", OrbieCreationEvidence.format])
            #expect(try OrbieCreationEvidence.locate(token, output: tokens.stdoutString, hostID: host) == nil)
        }
    }

    @Test
    func ambiguousOwnershipIsKnownNotToHaveLaunched() async throws {
        try await withTmux { tmux, host, _ in
            let placement = OrbieSessionPlacement(hostID: host, tmux: tmux)
            _ = try await tmux.createSession(baseName: "first", width: 120, height: 40, sessionOptions: placement.sessionOptions)
            let other = try await tmux.createSession(baseName: "second", width: 120, height: 40)
            try #require(try await tmux.runTmuxCommand(["set-option", "-t", TmuxService.sessionTarget(other.sessionName), OrbieSessionPlacement.ownerOption, host.uuidString]).isSuccess)
            let result = try await tmux.captureWorkspacePane(target: other.paneId)
            var invoked = false
            await #expect(throws: OrbieSessionPlacement.NotStarted.self) {
                try await placement.launch(anchor: nil) { _ in
                    invoked = true
                    throw CancellationError()
                }
            }
            #expect(!invoked)
            _ = try await tmux.runTmuxCommand(["set-option", "-u", "-t", TmuxService.sessionTarget(other.sessionName), OrbieSessionPlacement.ownerOption])
            let identity = try await placement.launch(anchor: nil) { session in
                invoked = true
                let target = try #require(session)
                let pane = try await tmux.newWindow(sessionName: target.name, expectedWorkspacePane: target.identity)
                return .init(paneID: pane, scope: .init(hostID: host, serverID: target.identity.serverID), pluginID: "codex")
            }
            #expect(invoked && identity.sessionID != result.identity.sessionID)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func roleResumeRestoresOrbiterTabTitleInTmux(inPlace: Bool, existingRoom: Bool) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                // When inPlace && !existingRoom, reuse an external room to verify non-bot custom title preservation.
                var sourcePane: PaneInfo?
                if existingRoom {
                    let shared = try await launchTestRole(placement, tmux: tmux, token: UUID())
                    sourcePane = tmux.panes.first { $0.workspaceIdentity?.isSamePane(as: shared) == true }
                } else if inPlace {
                    let room = try await tmux.createSession(baseName: "work", width: 120, height: 40, firstWindowName: "Custom Research")
                    sourcePane = try await tmux.captureWorkspacePane(target: room.paneId).info
                }

                let targetPaneID: UUID
                if inPlace, let source = sourcePane, let sourceIdentity = source.workspaceIdentity {
                    targetPaneID = sourceIdentity.paneID
                    if existingRoom {
                        try await tmux.renameWindow(target: source.stableWindowId, name: "Resume", expectedWorkspacePane: sourceIdentity)
                    }
                } else {
                    targetPaneID = UUID()
                }

                let agentID = AgentID(hostID: f.hostID, paneID: targetPaneID)
                let expectedTitle: String
                let record: OrbiterRecord
                if inPlace, !existingRoom {
                    expectedTitle = "Custom Research"
                    record = OrbiterRecord(
                        agentID: agentID,
                        creation: .init(id: UUID(), title: "Initial Task Title", directory: f.root.path, pluginID: "codex", providerID: nil, forkSource: nil)
                    )
                } else {
                    var bot = OrbiterBot()
                    bot.icon = "✦"
                    bot.name = "Daily Digest"
                    bot.directory = f.root.path
                    expectedTitle = bot.displayName
                    record = OrbiterRecord(bot: bot, agentID: agentID)
                }
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [record]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: UUID().uuidString, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    if inPlace, let source = sourcePane {
                        let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", source.paneId, "/bin/zsh", "-f"])
                        try #require(stopped.isSuccess)
                        for _ in 0..<100 {
                            do {
                                _ = try await coordinator.tmuxService.stoppedRoleSnapshot(source)
                                break
                            } catch { try await Task.sleep(for: .milliseconds(10)) }
                        }
                    }

                    await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                    let intent = try #require(try await recovery.entry(agentID)?.intent)
                    let resumedPane = try #require(intent.pane)
                    let panes = await tmux.refreshPanes()
                    let livePane = try #require(panes.first { $0.workspaceIdentity?.isSamePane(as: resumedPane) == true })
                    #expect(livePane.windowName == expectedTitle)
                    #expect(intent.title == expectedTitle)
                    if inPlace, existingRoom {
                        #expect(coordinator.windowRenameTitles[resumedPane.windowID] == expectedTitle)
                    }
                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: ["native-applied", "deferred-retry", "uncertain-no-retry", "manual-rename-supersedes"])
    func resumedRoleTitleSyncRenamesNativeSessionAndHonorsGuards(scenario: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let conversationID = UUID().uuidString
        let expectedTitle = "✦ Daily Digest"
        let liveWindowTitle = LockIsolated(scenario == "manual-rename-supersedes" ? "Manual Title" : expectedTitle)
        let renameAttempts = LockIsolated<[String]>([])
        let sep = String(PaneInfo.fieldSeparator)
        let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime-1", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
            controlCapabilities: caps
        )

        do {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[LoginItemService.self] = .previewValue
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-1" }
                $0[CodexNativeChatClient.self].binding = { _, _ in binding }
                $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
                $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                    #expect(convID == conversationID)
                    let title = try! String(contentsOf: titleFile, encoding: .utf8)
                    let attempt = renameAttempts.withValue { list -> Int in
                        list.append(title)
                        return list.count
                    }
                    switch scenario {
                    case "deferred-retry" where attempt == 1:
                        return .deferred(reason: "Still starting", canRetry: true)
                    case "uncertain-no-retry":
                        return .uncertain(reason: "RPC reply lost")
                    default:
                        try! await MainActor.run {
                            try beforeWrite { }
                        }
                        return .applied(title)
                    }
                }
                $0[ProcessRunner.self].run = { executable, args, _, _ in
                    let out: String
                    if executable == "/bin/ps" {
                        out = "100 1 zsh\n123 100 codex\n"
                    } else if args.last?.contains("#{pane_pid}") == true {
                        out = "%1\(sep)100\(sep)\(f.root.path)\n"
                    } else if args.contains("list-panes") || args.contains("display-message") {
                        out = [
                            "%1", "Orbie", "0", "0", "codex", f.root.path, "120", "40",
                            "1", "", "", liveWindowTitle.value, "1",
                            "", "", "", "@1", workspace.serverID, workspace.sessionID.uuidString,
                            workspace.windowID.uuidString, workspace.paneID.uuidString, "$1", "0",
                        ].joined(separator: sep)
                    } else {
                        out = ""
                    }
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
            } operation: {
                let settings = AppSettings()
                settings.tmuxPath = "/bin/sh"
                let coordinator = AppCoordinator(settings: settings)
                coordinator.agentRuntimeCatalog = f.catalog
                coordinator.tmuxService.workflowInputGate = f.gate
                coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20), .milliseconds(20)]
                let registry = PluginRegistry()
                coordinator.pluginRegistry = registry
                try await registry.enable("codex", host: MockPluginHost(), env: .init(
                    pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                    settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)),
                    marketplaceSource: f.root
                ))
                coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)

                let pane = PaneState(
                    paneId: "%1", sessionName: "Orbie", tmuxWindowId: "@1", currentPath: f.root.path,
                    isActive: true, windowName: liveWindowTitle.value,
                    agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime-1"),
                    claudeSessionID: conversationID,
                    workspaceIdentity: workspace
                )
                coordinator.windowManager.setPaneStatesForPreview([pane])

                let intentID = UUID()
                if scenario == "native-applied" {
                    // Drive end-to-end through AgentRoleRecovery.confirmResume -> onResumedTitleSync -> scheduleResumedRoleTitleSync.
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let agentID = AgentID(hostID: f.hostID, paneID: workspace.paneID)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: true
                    )
                    let file = f.paths.orbieStateRoot.appendingPathComponent("resume.json")
                    try FileManager.default.createDirectory(at: f.paths.orbieStateRoot, withIntermediateDirectories: true)
                    let entry = AgentRoleRecovery.Entry(
                        agentID: agentID,
                        descriptor: descriptor,
                        intent: .init(id: intentID, attempted: true, pane: workspace, inPlace: true, title: expectedTitle)
                    )
                    try JSONEncoder().encode([entry]).write(to: file)
                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 123, processRuntimeID: "runtime-1",
                        workspacePane: workspace, paneID: "%1", conversationID: conversationID,
                        displayName: "Orbie · \(expectedTitle)", workingDirectory: f.root.path,
                        capabilities: nil, readiness: .ready
                    )
                    try await recovery.confirmResume(live)
                    for _ in 0..<100 where renameAttempts.value.isEmpty {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    await coordinator.roleResumeTitleSyncTasks[intentID]?.value
                } else {
                    let sync = AgentRoleRecovery.ResumedTitleSync(
                        intentID: intentID,
                        paneID: "%1",
                        workspacePane: workspace,
                        pluginID: "codex",
                        runtimeID: "runtime-1",
                        conversationID: conversationID,
                        title: expectedTitle
                    )
                    coordinator.scheduleResumedRoleTitleSync(sync)
                    await coordinator.roleResumeTitleSyncTasks[intentID]?.value
                }

                switch scenario {
                case "native-applied":
                    #expect(renameAttempts.value == [expectedTitle])
                case "deferred-retry":
                    #expect(renameAttempts.value == [expectedTitle, expectedTitle])
                case "uncertain-no-retry":
                    #expect(renameAttempts.value == [expectedTitle])
                case "manual-rename-supersedes":
                    #expect(renameAttempts.value.isEmpty)
                default:
                    Issue.record("Unexpected scenario \(scenario)")
                }
                #expect(coordinator.roleResumeTitleSyncTasks.isEmpty)
                await registry.disable("codex")
            }
        } catch {
            try await f.cleanup()
            throw error
        }
        try await f.cleanup()
    }

    @Test(arguments: [true, false])
    func concurrentManualRenameWinsOverAutomaticRoleResumeRename(manualFirst: Bool) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let shared = try await launchTestRole(placement, tmux: tmux, token: UUID())
                let source = try #require(tmux.panes.first { $0.workspaceIdentity?.isSamePane(as: shared) == true })
                let original = try #require(source.workspaceIdentity)
                try await tmux.renameWindow(target: source.stableWindowId, name: "Resume", expectedWorkspacePane: original)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "During Rename"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: original.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let autoRenameEntered = LockIsolated(false)
                let releaseAutoRename = LockIsolated(false)
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[CodexNativeChatClient.self].rename = { _, _, _, titleFile, _, _ in
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        renameCalls.withValue { $0.append(title) }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithLaunch = { path, arguments, environment, timeout, launch in
                        let isAutoRename = arguments.contains(where: { $0.contains("During Rename") })
                        if isAutoRename, manualFirst {
                            // Pass the Swift launch-boundary revision check first, then delay the
                            // tmux subprocess until after the manual rename has committed in tmux.
                            try await MainActor.run {
                                try launch { }
                            }
                            autoRenameEntered.setValue(true)
                            while !releaseAutoRename.value {
                                try await Task.sleep(for: .milliseconds(10))
                            }
                            return try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                        }
                        return try await runner.runWithLaunch(executable: path, arguments: arguments, environment: environment, timeout: timeout, launch: launch)
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", source.paneId, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(source)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    if manualFirst {
                        let restoreTask = Task {
                            await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                        }
                        for _ in 0..<200 where !autoRenameEntered.value {
                            try await Task.sleep(for: .milliseconds(10))
                        }
                        #expect(autoRenameEntered.value)
                        _ = try await coordinator.renameTerminalWindow(
                            source.stableWindowId,
                            name: "Manual Choice",
                            expectedWorkspacePane: original,
                            expectedAgentTarget: nil
                        )
                        let mid = try await tmux.captureWorkspacePane(target: source.paneId)
                        #expect(mid.info.windowName == "Manual Choice")
                        #expect(coordinator.windowRenameRevisions[original.windowID] == 1)
                        releaseAutoRename.setValue(true)
                        _ = await restoreTask.value
                    } else {
                        await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                        let afterAuto = try await tmux.captureWorkspacePane(target: source.paneId)
                        #expect(afterAuto.info.windowName == "✦ During Rename")
                        _ = try await coordinator.renameTerminalWindow(
                            source.stableWindowId,
                            name: "Manual Choice",
                            expectedWorkspacePane: original,
                            expectedAgentTarget: nil
                        )
                    }

                    let finalPane = try await tmux.captureWorkspacePane(target: source.paneId)
                    #expect(finalPane.info.windowName == "Manual Choice")
                    #expect(coordinator.windowRenameTitles[original.windowID] == "Manual Choice")

                    // Confirming the resumed runtime must never push the superseded automatic title.
                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 123, processRuntimeID: "rt",
                        workspacePane: finalPane.identity, paneID: finalPane.info.paneId, conversationID: conversationID,
                        displayName: "Orbie · Manual Choice", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    try await recovery.confirmResume(live)
                    for task in coordinator.roleResumeTitleSyncTasks.values {
                        await task.value
                    }
                    #expect(renameCalls.value.isEmpty)
                    let untouched = try await tmux.captureWorkspacePane(target: source.paneId)
                    #expect(untouched.info.windowName == "Manual Choice")
                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: ["checkPendingRestore", "captureSnapshot"], [false, true])
    func inPlaceResumeLostReplyCompensatesWindowTitleAndSessionSync(route: String, manualRename: Bool) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let shared = try await launchTestRole(placement, tmux: tmux, token: UUID())
                let source = try #require(tmux.panes.first { $0.workspaceIdentity?.isSamePane(as: shared) == true })
                let original = try #require(source.workspaceIdentity)
                try await tmux.renameWindow(target: source.stableWindowId, name: "Resume", expectedWorkspacePane: original)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: original.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let launchAttempts = LockIsolated(0)
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-lost", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-lost" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                        #expect(convID == conversationID)
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        try! await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0.append(title) } }
                        }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithInput = { path, arguments, environment, timeout, input in
                        let real = try await runner.runWithInput(executable: path, arguments: arguments, environment: environment, timeout: timeout, input: input)
                        if let script = String(data: input, encoding: .utf8), script.contains(AgentRoleRecovery.launchTokenOption) {
                            launchAttempts.withValue { $0 += 1 }
                            // Simulate a lost reply AFTER tmux has executed respawn-pane and stored the resume token.
                            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("simulated lost ack".utf8))
                        }
                        return real
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", source.paneId, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n777 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        return try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", source.paneId, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(source)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    // Lost reply throws before applyResumedRoleWindowTitle runs, leaving tmux window at "Resume".
                    await #expect(throws: AgentRestartError.self) { try await recovery.restore(agentID) }
                    #expect(launchAttempts.value == 1)
                    let savedIntent = try #require(try await recovery.entry(agentID)?.intent)
                    #expect(savedIntent.attempted)
                    #expect(savedIntent.pane == nil)
                    #expect(savedIntent.windowTitleApplied == false)
                    #expect(savedIntent.previousWindowName == "Resume")
                    #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "Resume")

                    if manualRename {
                        _ = try await coordinator.renameTerminalWindow(
                            source.stableWindowId,
                            name: "Manual Override",
                            expectedWorkspacePane: original,
                            expectedAgentTarget: nil
                        )
                    }

                    let current = try await tmux.captureWorkspacePane(target: source.paneId)
                    let refreshedPanes = await coordinator.tmuxService.refreshPanes()
                    coordinator.windowManager.updatePaneStates(from: refreshedPanes)
                    var state = try #require(coordinator.windowManager.paneStates[source.paneId])
                    state.agentSession = .init(paneId: source.paneId, pluginID: "codex", state: .idle, processRuntimeID: "runtime-lost")
                    state.claudeSessionID = conversationID
                    coordinator.windowManager.setPaneStatesForPreview([state])

                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 777, processRuntimeID: "runtime-lost",
                        workspacePane: current.identity, paneID: source.paneId, conversationID: conversationID,
                        displayName: "Orbie · \(current.info.windowName)", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    f.observations = [AgentWorkflowObservation(live)]

                    if route == "checkPendingRestore" {
                        let verified = try #require(try await recovery.checkPendingRestore(agentID))
                        #expect(verified.conversationID == conversationID)
                    } else {
                        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: state)), processID: "777", runtimeID: "runtime-lost")
                        let snapshot = WorkspaceRecoveryPane(id: original.paneID, runtimeID: source.paneId, directory: f.root.path, agent: descriptor, agentIdentity: identity)
                        try await recovery.captureSnapshot(
                            agentID,
                            pane: snapshot,
                            state: state,
                            detected: .init(path: f.root.path, pluginID: "codex", processIDs: ["777"]),
                            scanAvailable: true,
                            windowName: current.info.windowName,
                            runtimeID: { _ in "runtime-lost" }
                        )
                    }

                    if !manualRename {
                        for _ in 0..<100 {
                            if coordinator.roleResumeTitleSyncTasks[savedIntent.id] != nil || !renameCalls.value.isEmpty {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(10))
                        }
                    }
                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value
                    // Allow any scheduled MainActor hop to settle when manualRename aborted immediately.
                    try await Task.sleep(for: .milliseconds(50))
                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value

                    #expect(launchAttempts.value == 1)
                    #expect(try await recovery.entry(agentID)?.intent == nil)
                    let finalPane = try await tmux.captureWorkspacePane(target: source.paneId)
                    if manualRename {
                        #expect(finalPane.info.windowName == "Manual Override")
                        #expect(renameCalls.value.isEmpty)
                    } else {
                        #expect(finalPane.info.windowName == "✦ Lost Reply")
                        #expect(coordinator.windowRenameTitles[original.windowID] == "✦ Lost Reply")
                        #expect(renameCalls.value == ["✦ Lost Reply"])
                    }
                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: ["✦ Team #Swift", "✦ Docs ## Product", "✦ Issue #123"])
    func roleResumeAndOrdinaryCreationPreserveHashFormatTitlesInTmux(title: String) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: true)
                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                // Control group: ordinary unguarded session & window creation keep literal `#` / `##` without double-escaping.
                let plain = try await tmux.createSession(baseName: "plain", width: 120, height: 40, firstWindowName: title)
                #expect(try await tmux.captureWorkspacePane(target: plain.paneId).info.windowName == title)
                let plainSecond = try await tmux.newWindow(sessionName: plain.sessionName, windowName: title)
                #expect(try await tmux.captureWorkspacePane(target: plainSecond).info.windowName == title)

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                    coordinator.orbieSessionPlacement = placement
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)

                    func makeBotRecord(agentID: AgentID) -> OrbiterRecord {
                        var bot = OrbiterBot()
                        bot.icon = String(title.prefix(1))
                        bot.name = String(title.dropFirst(2))
                        bot.directory = f.root.path
                        #expect(bot.displayName == title)
                        return OrbiterRecord(bot: bot, agentID: agentID)
                    }

                    // 1. Closed-tab resume creating a brand-new Orbie room.
                    let firstAgent = AgentID(hostID: f.hostID, paneID: UUID())
                    let secondAgent = AgentID(hostID: f.hostID, paneID: UUID())
                    try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(
                        hostID: f.hostID,
                        agents: [makeBotRecord(agentID: firstAgent), makeBotRecord(agentID: secondAgent)]
                    ))
                    let descriptor1 = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: UUID().uuidString, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(firstAgent, descriptor: descriptor1, invalidated: false)
                    await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(firstAgent) }
                    let firstIntent = try #require(try await recovery.entry(firstAgent)?.intent)
                    let firstPane = try #require(firstIntent.pane)
                    let firstLive = try #require(await tmux.refreshPanes().first { $0.workspaceIdentity?.isSamePane(as: firstPane) == true })
                    #expect(firstLive.windowName == title)
                    #expect(firstIntent.title == title)

                    // 2. Closed-tab resume adding a window to the existing Orbie room.
                    let descriptor2 = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: UUID().uuidString, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(secondAgent, descriptor: descriptor2, invalidated: false)
                    await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(secondAgent) }
                    let secondIntent = try #require(try await recovery.entry(secondAgent)?.intent)
                    let secondPane = try #require(secondIntent.pane)
                    let secondLive = try #require(await tmux.refreshPanes().first { $0.workspaceIdentity?.isSamePane(as: secondPane) == true })
                    #expect(secondLive.windowName == title)
                    #expect(secondIntent.title == title)

                    // 3. In-place resume restoring a "Resume" tab to the exact literal title.
                    try await tmux.renameWindow(target: secondLive.stableWindowId, name: "Resume", expectedWorkspacePane: secondPane)
                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", secondLive.paneId, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(secondLive)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }
                    let inPlaceAgent = AgentID(hostID: f.hostID, paneID: secondPane.paneID)
                    try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [makeBotRecord(agentID: inPlaceAgent)]))
                    try await recovery.capture(inPlaceAgent, descriptor: descriptor2, invalidated: false)
                    await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(inPlaceAgent) }
                    let thirdIntent = try #require(try await recovery.entry(inPlaceAgent)?.intent)
                    let thirdLive = try await tmux.captureWorkspacePane(target: secondLive.paneId)
                    #expect(thirdLive.info.windowName == title)
                    #expect(thirdIntent.title == title)

                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: ["Resume", "✦ Old Bot"], ["checkPendingRestore", "captureSnapshot"])
    func preflightManualRenameWinsOverAutomaticRoleResumeRename(initialTitle: String, route: String) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let shared = try await launchTestRole(placement, tmux: tmux, token: UUID())
                let source = try #require(tmux.panes.first { $0.workspaceIdentity?.isSamePane(as: shared) == true })
                let original = try #require(source.workspaceIdentity)
                try await tmux.renameWindow(target: source.stableWindowId, name: initialTitle, expectedWorkspacePane: original)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: original.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let preflightPaused = LockIsolated(false)
                let releasePreflight = LockIsolated(false)
                let pauseArmed = LockIsolated(false)
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-preflight", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-preflight" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, _, titleFile, _, _ in
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        renameCalls.withValue { $0.append(title) }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments.first == "-t", pauseArmed.value {
                            let shouldPause = preflightPaused.withValue { already in
                                if already {
                                    return false
                                }
                                already = true
                                return true
                            }
                            if shouldPause {
                                while !releasePreflight.value {
                                    try await Task.sleep(for: .milliseconds(10))
                                }
                            }
                        }
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", source.paneId, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n778 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        return try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", source.paneId, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(source)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    pauseArmed.setValue(true)
                    let restoreTask = Task {
                        await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                    }
                    for _ in 0..<200 where !preflightPaused.value {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    #expect(preflightPaused.value)

                    _ = try await coordinator.renameTerminalWindow(
                        source.stableWindowId,
                        name: "Manual Choice",
                        expectedWorkspacePane: original,
                        expectedAgentTarget: nil
                    )
                    #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "Manual Choice")
                    #expect(coordinator.windowRenameRevisions[original.windowID] == 1)

                    releasePreflight.setValue(true)
                    _ = await restoreTask.value

                    #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "Manual Choice")
                    #expect(coordinator.windowRenameTitles[original.windowID] == "Manual Choice")

                    let current = try await tmux.captureWorkspacePane(target: source.paneId)
                    let refreshedPanes = await coordinator.tmuxService.refreshPanes()
                    coordinator.windowManager.updatePaneStates(from: refreshedPanes)
                    var state = try #require(coordinator.windowManager.paneStates[source.paneId])
                    state.agentSession = .init(paneId: source.paneId, pluginID: "codex", state: .idle, processRuntimeID: "runtime-preflight")
                    state.claudeSessionID = conversationID
                    coordinator.windowManager.setPaneStatesForPreview([state])

                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 778, processRuntimeID: "runtime-preflight",
                        workspacePane: current.identity, paneID: source.paneId, conversationID: conversationID,
                        displayName: "Orbie · Manual Choice", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    f.observations = [AgentWorkflowObservation(live)]

                    if route == "checkPendingRestore" {
                        let verified = try #require(try await recovery.checkPendingRestore(agentID))
                        #expect(verified.conversationID == conversationID)
                    } else {
                        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: state)), processID: "778", runtimeID: "runtime-preflight")
                        let snapshot = WorkspaceRecoveryPane(id: original.paneID, runtimeID: source.paneId, directory: f.root.path, agent: descriptor, agentIdentity: identity)
                        try await recovery.captureSnapshot(
                            agentID,
                            pane: snapshot,
                            state: state,
                            detected: .init(path: f.root.path, pluginID: "codex", processIDs: ["778"]),
                            scanAvailable: true,
                            windowName: current.info.windowName,
                            runtimeID: { _ in "runtime-preflight" }
                        )
                    }

                    try await Task.sleep(for: .milliseconds(50))
                    for task in coordinator.roleResumeTitleSyncTasks.values {
                        await task.value
                    }

                    #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "Manual Choice")
                    #expect(coordinator.windowRenameTitles[original.windowID] == "Manual Choice")
                    #expect(renameCalls.value.isEmpty)
                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: ["lost-ack", "not-sent", "not-sent-manual-override"], ["Resume", "✦ Old Bot"])
    func inPlaceWindowRenameFailureRecoversTitleAndNeverWritesStaleTitle(failureMode: String, initialTitle: String) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let shared = try await launchTestRole(placement, tmux: tmux, token: UUID())
                let source = try #require(tmux.panes.first { $0.workspaceIdentity?.isSamePane(as: shared) == true })
                let original = try #require(source.workspaceIdentity)
                try await tmux.renameWindow(target: source.stableWindowId, name: initialTitle, expectedWorkspacePane: original)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: original.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let launchAttempts = LockIsolated(0)
                let failedFirstRename = LockIsolated(false)
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-rename-fail", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-rename-fail" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                        #expect(convID == conversationID)
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        try! await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0.append(title) } }
                        }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithInput = { path, arguments, environment, timeout, input in
                        if let script = String(data: input, encoding: .utf8), script.contains(AgentRoleRecovery.launchTokenOption) {
                            launchAttempts.withValue { $0 += 1 }
                        }
                        return try await runner.runWithInput(executable: path, arguments: arguments, environment: environment, timeout: timeout, input: input)
                    }
                    $0[ProcessRunner.self].runWithLaunch = { path, arguments, environment, timeout, launch in
                        let isAutoRename = arguments.contains(where: { $0.contains("Lost Reply") })
                        if isAutoRename {
                            let shouldFail = failedFirstRename.withValue { already in
                                if already {
                                    return false
                                }
                                already = true
                                return true
                            }
                            if shouldFail {
                                if failureMode == "lost-ack" {
                                    // tmux executes and changes the window title, then reply is lost.
                                    _ = try await runner.runWithLaunch(executable: path, arguments: arguments, environment: environment, timeout: timeout, launch: launch)
                                }
                                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("simulated rename failure".utf8))
                            }
                        }
                        return try await runner.runWithLaunch(executable: path, arguments: arguments, environment: environment, timeout: timeout, launch: launch)
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", source.paneId, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n779 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        return try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    if initialTitle == "✦ Old Bot" {
                        // Simulate a prior manual rename to verify tracked title reconciliation on lost-ack.
                        coordinator.windowRenameRevisions[original.windowID] = 1
                        coordinator.windowRenameTitles[original.windowID] = initialTitle
                    }
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", source.paneId, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(source)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                    #expect(launchAttempts.value == 1)
                    let savedIntent = try #require(try await recovery.entry(agentID)?.intent)
                    #expect(savedIntent.title == "✦ Lost Reply")
                    #expect(savedIntent.windowTitleApplied == false)
                    #expect(savedIntent.previousWindowName == initialTitle)

                    if failureMode == "lost-ack" {
                        #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "✦ Lost Reply")
                    } else {
                        #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == initialTitle)
                    }

                    if failureMode == "not-sent-manual-override" {
                        _ = try await coordinator.renameTerminalWindow(
                            source.stableWindowId,
                            name: "Manual Override",
                            expectedWorkspacePane: original,
                            expectedAgentTarget: nil
                        )
                    }

                    let current = try await tmux.captureWorkspacePane(target: source.paneId)
                    let refreshedPanes = await coordinator.tmuxService.refreshPanes()
                    coordinator.windowManager.updatePaneStates(from: refreshedPanes)
                    var state = try #require(coordinator.windowManager.paneStates[source.paneId])
                    state.agentSession = .init(paneId: source.paneId, pluginID: "codex", state: .idle, processRuntimeID: "runtime-rename-fail")
                    state.claudeSessionID = conversationID
                    coordinator.windowManager.setPaneStatesForPreview([state])

                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 779, processRuntimeID: "runtime-rename-fail",
                        workspacePane: current.identity, paneID: source.paneId, conversationID: conversationID,
                        displayName: "Orbie · \(current.info.windowName)", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    try await recovery.confirmResume(live)

                    if failureMode != "not-sent-manual-override" {
                        for _ in 0..<100 {
                            if coordinator.roleResumeTitleSyncTasks[savedIntent.id] != nil || !renameCalls.value.isEmpty {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(10))
                        }
                    }
                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value
                    try await Task.sleep(for: .milliseconds(50))
                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value

                    #expect(launchAttempts.value == 1)
                    let finalPane = try await tmux.captureWorkspacePane(target: source.paneId)
                    if failureMode == "not-sent-manual-override" {
                        #expect(finalPane.info.windowName == "Manual Override")
                        #expect(coordinator.windowRenameTitles[original.windowID] == "Manual Override")
                        #expect(renameCalls.value.isEmpty)
                    } else {
                        #expect(finalPane.info.windowName == "✦ Lost Reply")
                        #expect(renameCalls.value == ["✦ Lost Reply"])
                    }
                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: [false, true], [true, false])
    func historyLookupManualRenameWinsOverAutomaticRoleResumeRename(hasDescriptor: Bool, manualRename: Bool) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let shared = try await launchTestRole(placement, tmux: tmux, token: UUID())
                let source = try #require(tmux.panes.first { $0.workspaceIdentity?.isSamePane(as: shared) == true })
                let original = try #require(source.workspaceIdentity)
                try await tmux.renameWindow(target: source.stableWindowId, name: "Resume", expectedWorkspacePane: original)

                let conversationID = UUID().uuidString
                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: original.paneID)
                let savedBinding = AgentWorkflowInstance(
                    id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 780, processRuntimeID: "runtime-history-prev",
                    workspacePane: original, paneID: source.paneId, conversationID: conversationID,
                    displayName: "Orbie · Resume", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                )
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(
                    .init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID, binding: savedBinding)])
                )

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let historyPaused = LockIsolated(false)
                let releaseHistory = LockIsolated(false)
                let historyCalls = LockIsolated(0)
                let launchAttempts = LockIsolated(0)
                let renameCalls = LockIsolated<[String]>([])
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-history", serverPID: 201, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in
                        let callIndex = historyCalls.withValue { count -> Int in
                            count += 1
                            return count
                        }
                        if callIndex == 1 {
                            historyPaused.setValue(true)
                            while !releaseHistory.value {
                                try await Task.sleep(for: .milliseconds(10))
                            }
                        }
                        return f.root.path
                    }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-history" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                        #expect(convID == conversationID)
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        try! await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0.append(title) } }
                        }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithInput = { path, arguments, environment, timeout, input in
                        if let script = String(data: input, encoding: .utf8), script.contains(AgentRoleRecovery.launchTokenOption) {
                            launchAttempts.withValue { $0 += 1 }
                        }
                        return try await runner.runWithInput(executable: path, arguments: arguments, environment: environment, timeout: timeout, input: input)
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", source.paneId, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n781 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        return try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    if hasDescriptor {
                        let descriptor = AgentResumeDescriptor(
                            pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                            configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                        )
                        try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)
                    }

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", source.paneId, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(source)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    let restoreTask = Task {
                        await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                    }
                    for _ in 0..<200 where !historyPaused.value {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    #expect(historyPaused.value)

                    if manualRename {
                        _ = try await coordinator.renameTerminalWindow(
                            source.stableWindowId,
                            name: "Manual Choice",
                            expectedWorkspacePane: original,
                            expectedAgentTarget: nil
                        )
                        #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "Manual Choice")
                        #expect(coordinator.windowRenameRevisions[original.windowID] == 1)
                    }

                    releaseHistory.setValue(true)
                    _ = await restoreTask.value

                    #expect(launchAttempts.value == 1)
                    #expect(historyCalls.value == (hasDescriptor ? 1 : 2))

                    let current = try await tmux.captureWorkspacePane(target: source.paneId)
                    let refreshedPanes = await coordinator.tmuxService.refreshPanes()
                    coordinator.windowManager.updatePaneStates(from: refreshedPanes)
                    var state = try #require(coordinator.windowManager.paneStates[source.paneId])
                    state.agentSession = .init(paneId: source.paneId, pluginID: "codex", state: .idle, processRuntimeID: "runtime-history")
                    state.claudeSessionID = conversationID
                    coordinator.windowManager.setPaneStatesForPreview([state])

                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 781, processRuntimeID: "runtime-history",
                        workspacePane: current.identity, paneID: source.paneId, conversationID: conversationID,
                        displayName: "Orbie · \(current.info.windowName)", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    f.observations = [AgentWorkflowObservation(live)]

                    let verified = try #require(try await recovery.checkPendingRestore(agentID))
                    #expect(verified.conversationID == conversationID)

                    if !manualRename {
                        for _ in 0..<100 {
                            if !coordinator.roleResumeTitleSyncTasks.isEmpty || !renameCalls.value.isEmpty {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(10))
                        }
                    }
                    try await Task.sleep(for: .milliseconds(50))
                    for task in coordinator.roleResumeTitleSyncTasks.values {
                        await task.value
                    }

                    #expect(launchAttempts.value == 1)
                    let finalPane = try await tmux.captureWorkspacePane(target: source.paneId)
                    if manualRename {
                        #expect(finalPane.info.windowName == "Manual Choice")
                        #expect(coordinator.windowRenameTitles[original.windowID] == "Manual Choice")
                        #expect(renameCalls.value.isEmpty)
                    } else {
                        #expect(finalPane.info.windowName == "✦ Lost Reply")
                        #expect(coordinator.windowRenameTitles[original.windowID] == "✦ Lost Reply")
                        #expect(renameCalls.value == ["✦ Lost Reply"])
                    }
                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: ["revert-to-original", "change-to-third", "none"], ["confirmResume", "captureSnapshot", "checkPendingRestore"])
    func lostAckWindowRenameRespectsSubsequentManualRevertOrChange(manualAction: String, route: String) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let shared = try await launchTestRole(placement, tmux: tmux, token: UUID())
                let source = try #require(tmux.panes.first { $0.workspaceIdentity?.isSamePane(as: shared) == true })
                let original = try #require(source.workspaceIdentity)
                try await tmux.renameWindow(target: source.stableWindowId, name: "✦ Old Bot", expectedWorkspacePane: original)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: original.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let launchAttempts = LockIsolated(0)
                let autoRenameAttempts = LockIsolated(0)
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-lost-revert", serverPID: 202, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-lost-revert" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                        #expect(convID == conversationID)
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        try! await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0.append(title) } }
                        }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithInput = { path, arguments, environment, timeout, input in
                        if let script = String(data: input, encoding: .utf8), script.contains(AgentRoleRecovery.launchTokenOption) {
                            launchAttempts.withValue { $0 += 1 }
                        }
                        return try await runner.runWithInput(executable: path, arguments: arguments, environment: environment, timeout: timeout, input: input)
                    }
                    $0[ProcessRunner.self].runWithLaunch = { path, arguments, environment, timeout, launch in
                        if arguments.contains(where: { $0.contains("Lost Reply") }) {
                            let attempt = autoRenameAttempts.withValue { count -> Int in
                                count += 1
                                return count
                            }
                            if attempt == 1 {
                                _ = try await runner.runWithLaunch(executable: path, arguments: arguments, environment: environment, timeout: timeout, launch: launch)
                                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("simulated lost ack".utf8))
                            }
                        }
                        return try await runner.runWithLaunch(executable: path, arguments: arguments, environment: environment, timeout: timeout, launch: launch)
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", source.paneId, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n782 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        return try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", source.paneId, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(source)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                    #expect(launchAttempts.value == 1)
                    #expect(autoRenameAttempts.value == 1)
                    #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "✦ Lost Reply")
                    let savedIntent = try #require(try await recovery.entry(agentID)?.intent)
                    #expect(savedIntent.windowTitleApplied == false)

                    if manualAction == "revert-to-original" {
                        _ = try await coordinator.renameTerminalWindow(
                            source.stableWindowId,
                            name: "✦ Old Bot",
                            expectedWorkspacePane: original,
                            expectedAgentTarget: nil
                        )
                        #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "✦ Old Bot")
                        #expect(coordinator.windowRenameRevisions[original.windowID] == 1)
                    } else if manualAction == "change-to-third" {
                        _ = try await coordinator.renameTerminalWindow(
                            source.stableWindowId,
                            name: "Third Choice",
                            expectedWorkspacePane: original,
                            expectedAgentTarget: nil
                        )
                        #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "Third Choice")
                        #expect(coordinator.windowRenameRevisions[original.windowID] == 1)
                    }

                    let current = try await tmux.captureWorkspacePane(target: source.paneId)
                    let refreshedPanes = await coordinator.tmuxService.refreshPanes()
                    coordinator.windowManager.updatePaneStates(from: refreshedPanes)
                    var state = try #require(coordinator.windowManager.paneStates[source.paneId])
                    state.agentSession = .init(paneId: source.paneId, pluginID: "codex", state: .idle, processRuntimeID: "runtime-lost-revert")
                    state.claudeSessionID = conversationID
                    coordinator.windowManager.setPaneStatesForPreview([state])

                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 782, processRuntimeID: "runtime-lost-revert",
                        workspacePane: current.identity, paneID: source.paneId, conversationID: conversationID,
                        displayName: "Orbie · \(current.info.windowName)", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    f.observations = [AgentWorkflowObservation(live)]

                    if route == "confirmResume" {
                        try await recovery.confirmResume(live)
                    } else if route == "checkPendingRestore" {
                        let verified = try #require(try await recovery.checkPendingRestore(agentID))
                        #expect(verified.conversationID == conversationID)
                    } else {
                        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: state)), processID: "782", runtimeID: "runtime-lost-revert")
                        let snapshot = WorkspaceRecoveryPane(id: original.paneID, runtimeID: source.paneId, directory: f.root.path, agent: descriptor, agentIdentity: identity)
                        try await recovery.captureSnapshot(
                            agentID,
                            pane: snapshot,
                            state: state,
                            detected: .init(path: f.root.path, pluginID: "codex", processIDs: ["782"]),
                            scanAvailable: true,
                            windowName: current.info.windowName,
                            runtimeID: { _ in "runtime-lost-revert" }
                        )
                    }

                    if manualAction == "none" {
                        for _ in 0..<100 {
                            if coordinator.roleResumeTitleSyncTasks[savedIntent.id] != nil || !renameCalls.value.isEmpty {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(10))
                        }
                    }
                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value
                    try await Task.sleep(for: .milliseconds(50))
                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value

                    #expect(launchAttempts.value == 1)
                    #expect(autoRenameAttempts.value == 1)
                    let finalPane = try await tmux.captureWorkspacePane(target: source.paneId)
                    if manualAction == "revert-to-original" {
                        #expect(finalPane.info.windowName == "✦ Old Bot")
                        #expect(coordinator.windowRenameTitles[original.windowID] == "✦ Old Bot")
                        #expect(renameCalls.value.isEmpty)
                    } else if manualAction == "change-to-third" {
                        #expect(finalPane.info.windowName == "Third Choice")
                        #expect(coordinator.windowRenameTitles[original.windowID] == "Third Choice")
                        #expect(renameCalls.value.isEmpty)
                    } else {
                        #expect(finalPane.info.windowName == "✦ Lost Reply")
                        #expect(renameCalls.value == ["✦ Lost Reply"])
                    }
                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: ["lost-ack-manual-revert", "lost-ack-no-manual", "not-sent-no-manual"], ["confirmResume", "checkPendingRestore", "captureSnapshot"])
    func lostAckWindowRenameAcrossHostRestartRespectsManualRevertAndCompensatesUnmodified(scenario: String, route: String) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let shared = try await launchTestRole(placement, tmux: tmux, token: UUID())
                let source = try #require(tmux.panes.first { $0.workspaceIdentity?.isSamePane(as: shared) == true })
                let original = try #require(source.workspaceIdentity)
                try await tmux.renameWindow(target: source.stableWindowId, name: "✦ Old Bot", expectedWorkspacePane: original)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: original.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let launchAttempts = LockIsolated(0)
                let autoRenameAttempts = LockIsolated(0)
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-restart-revert", serverPID: 203, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-restart-revert" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                        #expect(convID == conversationID)
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        try! await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0.append(title) } }
                        }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithInput = { path, arguments, environment, timeout, input in
                        if let script = String(data: input, encoding: .utf8), script.contains(AgentRoleRecovery.launchTokenOption) {
                            launchAttempts.withValue { $0 += 1 }
                        }
                        return try await runner.runWithInput(executable: path, arguments: arguments, environment: environment, timeout: timeout, input: input)
                    }
                    $0[ProcessRunner.self].runWithLaunch = { path, arguments, environment, timeout, launch in
                        if arguments.contains(where: { $0.contains("Lost Reply") }) {
                            let attempt = autoRenameAttempts.withValue { count -> Int in
                                count += 1
                                return count
                            }
                            if attempt == 1 {
                                if scenario != "not-sent-no-manual" {
                                    _ = try await runner.runWithLaunch(executable: path, arguments: arguments, environment: environment, timeout: timeout, launch: launch)
                                }
                                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("simulated rename failure".utf8))
                            }
                        }
                        return try await runner.runWithLaunch(executable: path, arguments: arguments, environment: environment, timeout: timeout, launch: launch)
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", source.paneId, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n783 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        return try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", source.paneId, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(source)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                    #expect(launchAttempts.value == 1)
                    #expect(autoRenameAttempts.value == 1)
                    let savedIntent = try #require(try await recovery.entry(agentID)?.intent)
                    #expect(savedIntent.windowTitleApplied == false)

                    if scenario == "lost-ack-manual-revert" {
                        #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "✦ Lost Reply")
                        _ = try await coordinator.renameTerminalWindow(
                            source.stableWindowId,
                            name: "✦ Old Bot",
                            expectedWorkspacePane: original,
                            expectedAgentTarget: nil
                        )
                        #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "✦ Old Bot")
                        #expect(coordinator.windowRenameRevisions[original.windowID] == 1)
                    } else if scenario == "lost-ack-no-manual" {
                        #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "✦ Lost Reply")
                    } else {
                        #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "✦ Old Bot")
                    }
                    await registry.disable("codex")

                    // Simulate Host restart: fresh coordinator, fresh in-memory rename maps,
                    // fresh AgentRoleRecovery reading the same persisted resume.json and tmux server.
                    let restartedCoordinator = makeCoordinator(f, socket: socket)
                    restartedCoordinator.tmuxService.zdotDirOverride = f.root.path
                    restartedCoordinator.tmuxService.workflowInputGate = f.gate
                    restartedCoordinator.orbieSessionPlacement = OrbieSessionPlacement(hostID: f.hostID, tmux: restartedCoordinator.tmuxService)
                    restartedCoordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    let restartedRegistry = PluginRegistry()
                    restartedCoordinator.pluginRegistry = restartedRegistry
                    try await restartedRegistry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    restartedCoordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let restartedRecovery = try #require(restartedCoordinator.agentRoleRecovery)
                    #expect(restartedCoordinator.windowRenameRevisions.isEmpty)
                    #expect(restartedCoordinator.windowRenameTitles.isEmpty)

                    let current = try await tmux.captureWorkspacePane(target: source.paneId)
                    let refreshedPanes = await restartedCoordinator.tmuxService.refreshPanes()
                    restartedCoordinator.windowManager.updatePaneStates(from: refreshedPanes)
                    var state = try #require(restartedCoordinator.windowManager.paneStates[source.paneId])
                    state.agentSession = .init(paneId: source.paneId, pluginID: "codex", state: .idle, processRuntimeID: "runtime-restart-revert")
                    state.claudeSessionID = conversationID
                    restartedCoordinator.windowManager.setPaneStatesForPreview([state])

                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 783, processRuntimeID: "runtime-restart-revert",
                        workspacePane: current.identity, paneID: source.paneId, conversationID: conversationID,
                        displayName: "Orbie · \(current.info.windowName)", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    f.observations = [AgentWorkflowObservation(live)]

                    if route == "confirmResume" {
                        try await restartedRecovery.confirmResume(live)
                    } else if route == "checkPendingRestore" {
                        let verified = try #require(try await restartedRecovery.checkPendingRestore(agentID))
                        #expect(verified.conversationID == conversationID)
                    } else {
                        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: state)), processID: "783", runtimeID: "runtime-restart-revert")
                        let snapshot = WorkspaceRecoveryPane(id: original.paneID, runtimeID: source.paneId, directory: f.root.path, agent: descriptor, agentIdentity: identity)
                        try await restartedRecovery.captureSnapshot(
                            agentID,
                            pane: snapshot,
                            state: state,
                            detected: .init(path: f.root.path, pluginID: "codex", processIDs: ["783"]),
                            scanAvailable: true,
                            windowName: current.info.windowName,
                            runtimeID: { _ in "runtime-restart-revert" }
                        )
                    }

                    if scenario != "lost-ack-manual-revert" {
                        for _ in 0..<100 {
                            if restartedCoordinator.roleResumeTitleSyncTasks[savedIntent.id] != nil || !renameCalls.value.isEmpty {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(10))
                        }
                    }
                    await restartedCoordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value
                    try await Task.sleep(for: .milliseconds(50))
                    await restartedCoordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value

                    #expect(launchAttempts.value == 1)
                    #expect(try await restartedRecovery.entry(agentID)?.intent == nil)
                    let finalPane = try await tmux.captureWorkspacePane(target: source.paneId)
                    if scenario == "lost-ack-manual-revert" {
                        #expect(autoRenameAttempts.value == 1)
                        #expect(finalPane.info.windowName == "✦ Old Bot")
                        #expect(renameCalls.value.isEmpty)
                    } else if scenario == "lost-ack-no-manual" {
                        #expect(autoRenameAttempts.value == 1)
                        #expect(finalPane.info.windowName == "✦ Lost Reply")
                        #expect(renameCalls.value == ["✦ Lost Reply"])
                    } else {
                        #expect(autoRenameAttempts.value == 2)
                        #expect(finalPane.info.windowName == "✦ Lost Reply")
                        #expect(renameCalls.value == ["✦ Lost Reply"])
                    }
                    await restartedRegistry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: [false, true], ["confirmResume", "checkPendingRestore", "captureSnapshot"])
    func cliWindowRenameAfterLostAckPreventsOverwriteInProcessAndAcrossRestart(simulateRestart: Bool, route: String) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let shared = try await launchTestRole(placement, tmux: tmux, token: UUID())
                let source = try #require(tmux.panes.first { $0.workspaceIdentity?.isSamePane(as: shared) == true })
                let original = try #require(source.workspaceIdentity)
                try await tmux.renameWindow(target: source.stableWindowId, name: "✦ Old Bot", expectedWorkspacePane: original)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: original.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let launchAttempts = LockIsolated(0)
                let autoRenameAttempts = LockIsolated(0)
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-cli-rename", serverPID: 204, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-cli-rename" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                        #expect(convID == conversationID)
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        try! await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0.append(title) } }
                        }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithInput = { path, arguments, environment, timeout, input in
                        if let script = String(data: input, encoding: .utf8), script.contains(AgentRoleRecovery.launchTokenOption) {
                            launchAttempts.withValue { $0 += 1 }
                        }
                        return try await runner.runWithInput(executable: path, arguments: arguments, environment: environment, timeout: timeout, input: input)
                    }
                    $0[ProcessRunner.self].runWithLaunch = { path, arguments, environment, timeout, launch in
                        if arguments.contains(where: { $0.contains("Lost Reply") }) {
                            let attempt = autoRenameAttempts.withValue { count -> Int in
                                count += 1
                                return count
                            }
                            if attempt == 1 {
                                _ = try await runner.runWithLaunch(executable: path, arguments: arguments, environment: environment, timeout: timeout, launch: launch)
                                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("simulated lost ack".utf8))
                            }
                        }
                        return try await runner.runWithLaunch(executable: path, arguments: arguments, environment: environment, timeout: timeout, launch: launch)
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", source.paneId, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n784 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        return try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", source.paneId, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(source)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                    #expect(launchAttempts.value == 1)
                    #expect(autoRenameAttempts.value == 1)
                    #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "✦ Lost Reply")
                    let savedIntent = try #require(try await recovery.entry(agentID)?.intent)
                    #expect(savedIntent.windowTitleApplied == false)

                    let router = LiveAPIRequestRouter(
                        onWindowSetName: { windowId, name in
                            try await coordinator.renameCLIWindow(windowId, name: name)
                        }
                    )
                    let emptyResponse = await router.handleRequest(
                        JSONRPCRequest(id: "cli-empty", method: "window.set_name", params: [
                            "window_id": .string(source.stableWindowId),
                            "name": .string("   "),
                        ])
                    )
                    #expect(emptyResponse.error != nil)

                    let cliResponse = await router.handleRequest(
                        JSONRPCRequest(id: "cli-revert", method: "window.set_name", params: [
                            "window_id": .string(source.stableWindowId),
                            "name": .string("✦ Old Bot"),
                        ])
                    )
                    #expect(cliResponse.error == nil)
                    #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "✦ Old Bot")
                    #expect(coordinator.windowRenameRevisions[original.windowID] == 1)
                    #expect(renameCalls.value.isEmpty)

                    let activeCoordinator: AppCoordinator
                    let activeRegistry: PluginRegistry
                    let activeRecovery: AgentRoleRecovery
                    if simulateRestart {
                        await registry.disable("codex")
                        let restarted = makeCoordinator(f, socket: socket)
                        restarted.tmuxService.zdotDirOverride = f.root.path
                        restarted.tmuxService.workflowInputGate = f.gate
                        restarted.orbieSessionPlacement = OrbieSessionPlacement(hostID: f.hostID, tmux: restarted.tmuxService)
                        restarted.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                        let newRegistry = PluginRegistry()
                        restarted.pluginRegistry = newRegistry
                        try await newRegistry.enable("codex", host: MockPluginHost(), env: .init(
                            pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                            settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                            marketplaceSource: f.root
                        ))
                        restarted.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                        activeCoordinator = restarted
                        activeRegistry = newRegistry
                        activeRecovery = try #require(restarted.agentRoleRecovery)
                    } else {
                        activeCoordinator = coordinator
                        activeRegistry = registry
                        activeRecovery = recovery
                    }

                    let current = try await tmux.captureWorkspacePane(target: source.paneId)
                    let refreshedPanes = await activeCoordinator.tmuxService.refreshPanes()
                    activeCoordinator.windowManager.updatePaneStates(from: refreshedPanes)
                    var state = try #require(activeCoordinator.windowManager.paneStates[source.paneId])
                    state.agentSession = .init(paneId: source.paneId, pluginID: "codex", state: .idle, processRuntimeID: "runtime-cli-rename")
                    state.claudeSessionID = conversationID
                    activeCoordinator.windowManager.setPaneStatesForPreview([state])

                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 784, processRuntimeID: "runtime-cli-rename",
                        workspacePane: current.identity, paneID: source.paneId, conversationID: conversationID,
                        displayName: "Orbie · ✦ Old Bot", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    f.observations = [AgentWorkflowObservation(live)]

                    if route == "confirmResume" {
                        try await activeRecovery.confirmResume(live)
                    } else if route == "checkPendingRestore" {
                        let verified = try #require(try await activeRecovery.checkPendingRestore(agentID))
                        #expect(verified.conversationID == conversationID)
                    } else {
                        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: state)), processID: "784", runtimeID: "runtime-cli-rename")
                        let snapshot = WorkspaceRecoveryPane(id: original.paneID, runtimeID: source.paneId, directory: f.root.path, agent: descriptor, agentIdentity: identity)
                        try await activeRecovery.captureSnapshot(
                            agentID,
                            pane: snapshot,
                            state: state,
                            detected: .init(path: f.root.path, pluginID: "codex", processIDs: ["784"]),
                            scanAvailable: true,
                            windowName: current.info.windowName,
                            runtimeID: { _ in "runtime-cli-rename" }
                        )
                    }

                    await activeCoordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value
                    try await Task.sleep(for: .milliseconds(50))
                    await activeCoordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value

                    #expect(launchAttempts.value == 1)
                    #expect(autoRenameAttempts.value == 1)
                    #expect(try await activeRecovery.entry(agentID)?.intent == nil)
                    #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "✦ Old Bot")
                    #expect(renameCalls.value.isEmpty)
                    await activeRegistry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: ["rename-old-window-stale-identity", "rename-new-window"], ["confirmResume", "checkPendingRestore", "captureSnapshot"])
    func renamingOriginalSplitWindowWithPreMoveIdentityPreservesMovedOrbiterSessionRename(action: String, route: String) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                _ = try await launchTestRole(placement, tmux: tmux, token: UUID())

                let project = try await tmux.createSession(baseName: "project", width: 120, height: 40, firstWindowName: "Project")
                let siblingBefore = try await tmux.captureWorkspacePane(target: project.paneId)
                let splitPaneID = try await tmux.splitPane(project.paneId, horizontal: true)
                let roleBeforeMove = try await tmux.captureWorkspacePane(target: splitPaneID)
                let preMoveEditorIdentity = roleBeforeMove.identity
                let originalWindowStableID = roleBeforeMove.info.stableWindowId
                #expect(preMoveEditorIdentity.windowID == siblingBefore.identity.windowID)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: preMoveEditorIdentity.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let launchAttempts = LockIsolated(0)
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-split-move", serverPID: 205, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-split-move" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                        #expect(convID == conversationID)
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        try! await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0.append(title) } }
                        }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithInput = { path, arguments, environment, timeout, input in
                        if let script = String(data: input, encoding: .utf8), script.contains(AgentRoleRecovery.launchTokenOption) {
                            launchAttempts.withValue { $0 += 1 }
                        }
                        return try await runner.runWithInput(executable: path, arguments: arguments, environment: environment, timeout: timeout, input: input)
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", splitPaneID, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n785 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        return try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", splitPaneID, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(roleBeforeMove.info)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                    #expect(launchAttempts.value == 1)

                    let moved = try await tmux.captureWorkspacePane(target: splitPaneID)
                    let retained = try await tmux.captureWorkspacePane(target: project.paneId)
                    #expect(moved.identity.paneID == preMoveEditorIdentity.paneID)
                    #expect(moved.identity.windowID != preMoveEditorIdentity.windowID)
                    #expect(retained.identity.windowID == preMoveEditorIdentity.windowID)
                    #expect(moved.info.windowName == "✦ Lost Reply")
                    let savedIntent = try #require(try await recovery.entry(agentID)?.intent)
                    #expect(savedIntent.pane?.windowID == moved.identity.windowID)

                    let panesAfterMove = await coordinator.tmuxService.refreshPanes()
                    coordinator.windowManager.updatePaneStates(from: panesAfterMove)

                    if action == "rename-old-window-stale-identity" {
                        _ = try await coordinator.renameTerminalWindow(
                            originalWindowStableID,
                            name: "Project title",
                            expectedWorkspacePane: preMoveEditorIdentity,
                            expectedAgentTarget: nil
                        )
                        #expect(try await tmux.captureWorkspacePane(target: project.paneId).info.windowName == "Project title")
                        #expect(try await tmux.captureWorkspacePane(target: splitPaneID).info.windowName == "✦ Lost Reply")
                    } else {
                        _ = try await coordinator.renameTerminalWindow(
                            moved.info.stableWindowId,
                            name: "Manual Orbiter",
                            expectedWorkspacePane: moved.identity,
                            expectedAgentTarget: nil
                        )
                        #expect(try await tmux.captureWorkspacePane(target: splitPaneID).info.windowName == "Manual Orbiter")
                        #expect(try await tmux.captureWorkspacePane(target: project.paneId).info.windowName == "Project")
                    }

                    let current = try await tmux.captureWorkspacePane(target: splitPaneID)
                    let refreshedPanes = await coordinator.tmuxService.refreshPanes()
                    coordinator.windowManager.updatePaneStates(from: refreshedPanes)
                    var state = try #require(coordinator.windowManager.paneStates[splitPaneID])
                    state.agentSession = .init(paneId: splitPaneID, pluginID: "codex", state: .idle, processRuntimeID: "runtime-split-move")
                    state.claudeSessionID = conversationID
                    coordinator.windowManager.setPaneStatesForPreview([state])

                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 785, processRuntimeID: "runtime-split-move",
                        workspacePane: current.identity, paneID: splitPaneID, conversationID: conversationID,
                        displayName: "Orbie · \(current.info.windowName)", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    f.observations = [AgentWorkflowObservation(live)]

                    if route == "confirmResume" {
                        try await recovery.confirmResume(live)
                    } else if route == "checkPendingRestore" {
                        let verified = try #require(try await recovery.checkPendingRestore(agentID))
                        #expect(verified.conversationID == conversationID)
                    } else {
                        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: state)), processID: "785", runtimeID: "runtime-split-move")
                        let snapshot = WorkspaceRecoveryPane(id: preMoveEditorIdentity.paneID, runtimeID: splitPaneID, directory: f.root.path, agent: descriptor, agentIdentity: identity)
                        try await recovery.captureSnapshot(
                            agentID,
                            pane: snapshot,
                            state: state,
                            detected: .init(path: f.root.path, pluginID: "codex", processIDs: ["785"]),
                            scanAvailable: true,
                            windowName: current.info.windowName,
                            runtimeID: { _ in "runtime-split-move" }
                        )
                    }

                    if action == "rename-old-window-stale-identity" {
                        for _ in 0..<100 {
                            if coordinator.roleResumeTitleSyncTasks[savedIntent.id] != nil || !renameCalls.value.isEmpty {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(10))
                        }
                    }
                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value
                    try await Task.sleep(for: .milliseconds(50))
                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value

                    #expect(launchAttempts.value == 1)
                    #expect(try await recovery.entry(agentID)?.intent == nil)
                    let finalRetained = try await tmux.captureWorkspacePane(target: project.paneId)
                    let finalMoved = try await tmux.captureWorkspacePane(target: splitPaneID)
                    if action == "rename-old-window-stale-identity" {
                        #expect(finalRetained.info.windowName == "Project title")
                        #expect(finalMoved.info.windowName == "✦ Lost Reply")
                        #expect(renameCalls.value == ["✦ Lost Reply"])
                    } else {
                        #expect(finalRetained.info.windowName == "Project")
                        #expect(finalMoved.info.windowName == "Manual Orbiter")
                        #expect(renameCalls.value.isEmpty)
                    }
                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(
        arguments: [
            "after-split-before-move-return",
            "after-launch-before-return",
            "after-auto-rename-before-writeback-cli",
            "launch-lost-ack",
            "rename-moved-window-after-launch-lost-ack",
        ],
        ["confirmResume", "checkPendingRestore", "captureSnapshot"]
    )
    func splitMigrationInFlightOriginalWindowRenamePreservesMovedOrbiterSync(timing: String, route: String) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                _ = try await launchTestRole(placement, tmux: tmux, token: UUID())

                let project = try await tmux.createSession(baseName: "project", width: 120, height: 40, firstWindowName: "✦ Old Bot")
                let siblingBefore = try await tmux.captureWorkspacePane(target: project.paneId)
                let splitPaneID = try await tmux.splitPane(project.paneId, horizontal: true)
                let roleBeforeMove = try await tmux.captureWorkspacePane(target: splitPaneID)
                #expect(roleBeforeMove.identity.windowID == siblingBefore.identity.windowID)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: roleBeforeMove.identity.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let launchAttempts = LockIsolated(0)
                let paused = LockIsolated(false)
                let released = LockIsolated(false)
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-split-timing", serverPID: 206, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-split-timing" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                        #expect(convID == conversationID)
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        try! await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0.append(title) } }
                        }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithInput = { path, arguments, environment, timeout, input in
                        let isRoleLaunch = String(data: input, encoding: .utf8)?.contains(AgentRoleRecovery.launchTokenOption) == true
                        if isRoleLaunch {
                            launchAttempts.withValue { $0 += 1 }
                        }
                        let result = try await runner.runWithInput(executable: path, arguments: arguments, environment: environment, timeout: timeout, input: input)
                        if isRoleLaunch {
                            if timing == "after-launch-before-return" {
                                paused.setValue(true)
                                while !released.value {
                                    try await Task.sleep(for: .milliseconds(10))
                                }
                            } else if timing == "launch-lost-ack" || timing == "rename-moved-window-after-launch-lost-ack" {
                                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("simulated lost launch ack".utf8))
                            }
                        }
                        return result
                    }
                    $0[ProcessRunner.self].runWithLaunch = { path, arguments, environment, timeout, launch in
                        let result = try await runner.runWithLaunch(executable: path, arguments: arguments, environment: environment, timeout: timeout, launch: launch)
                        if timing == "after-auto-rename-before-writeback-cli", arguments.contains(where: { $0.contains("Lost Reply") }) {
                            let shouldPause = paused.withValue { already in
                                if already {
                                    return false
                                }
                                already = true
                                return true
                            }
                            if shouldPause {
                                while !released.value {
                                    try await Task.sleep(for: .milliseconds(10))
                                }
                            }
                        }
                        return result
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", splitPaneID, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n786 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        let result = try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                        if timing == "after-split-before-move-return", arguments.contains(where: { $0.contains("break-pane") }) {
                            let shouldPause = paused.withValue { already in
                                if already {
                                    return false
                                }
                                already = true
                                return true
                            }
                            if shouldPause {
                                while !released.value {
                                    try await Task.sleep(for: .milliseconds(10))
                                }
                            }
                        }
                        return result
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", splitPaneID, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(roleBeforeMove.info)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    let lostAck = timing == "launch-lost-ack" || timing == "rename-moved-window-after-launch-lost-ack"
                    if lostAck {
                        await #expect(throws: AgentRestartError.self) { try await recovery.restore(agentID) }
                        let savedIntent = try #require(try await recovery.entry(agentID)?.intent)
                        #expect(savedIntent.pane == nil)
                        #expect(savedIntent.windowTitleApplied == false)

                        let retainedNow = try await tmux.captureWorkspacePane(target: project.paneId)
                        let movedNow = try await tmux.captureWorkspacePane(target: splitPaneID)
                        #expect(movedNow.identity.windowID != retainedNow.identity.windowID)
                        let panesNow = await coordinator.tmuxService.refreshPanes()
                        coordinator.windowManager.updatePaneStates(from: panesNow)

                        if timing == "launch-lost-ack" {
                            _ = try await coordinator.renameTerminalWindow(
                                retainedNow.info.stableWindowId,
                                name: "Project title",
                                expectedWorkspacePane: retainedNow.identity,
                                expectedAgentTarget: nil
                            )
                        } else {
                            _ = try await coordinator.renameTerminalWindow(
                                movedNow.info.stableWindowId,
                                name: "Manual Orbiter",
                                expectedWorkspacePane: movedNow.identity,
                                expectedAgentTarget: nil
                            )
                        }
                    } else {
                        let restoreTask = Task {
                            await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                        }
                        for _ in 0..<200 where !paused.value {
                            try await Task.sleep(for: .milliseconds(10))
                        }
                        #expect(paused.value)

                        let retainedNow = try await tmux.captureWorkspacePane(target: project.paneId)
                        let movedNow = try await tmux.captureWorkspacePane(target: splitPaneID)
                        #expect(movedNow.identity.windowID != retainedNow.identity.windowID)
                        let panesNow = await coordinator.tmuxService.refreshPanes()
                        coordinator.windowManager.updatePaneStates(from: panesNow)

                        if timing == "after-auto-rename-before-writeback-cli" {
                            let router = LiveAPIRequestRouter(
                                onWindowSetName: { windowId, name in
                                    try await coordinator.renameCLIWindow(windowId, name: name)
                                }
                            )
                            let response = await router.handleRequest(
                                JSONRPCRequest(id: "cli-split-old", method: "window.set_name", params: [
                                    "window_id": .string(retainedNow.info.stableWindowId),
                                    "name": .string("Project title"),
                                ])
                            )
                            #expect(response.error == nil)
                        } else {
                            _ = try await coordinator.renameTerminalWindow(
                                retainedNow.info.stableWindowId,
                                name: "Project title",
                                expectedWorkspacePane: retainedNow.identity,
                                expectedAgentTarget: nil
                            )
                        }

                        released.setValue(true)
                        _ = await restoreTask.value
                    }

                    let savedIntent = try #require(try await recovery.entry(agentID)?.intent)
                    let current = try await tmux.captureWorkspacePane(target: splitPaneID)
                    let refreshedPanes = await coordinator.tmuxService.refreshPanes()
                    coordinator.windowManager.updatePaneStates(from: refreshedPanes)
                    var state = try #require(coordinator.windowManager.paneStates[splitPaneID])
                    state.agentSession = .init(paneId: splitPaneID, pluginID: "codex", state: .idle, processRuntimeID: "runtime-split-timing")
                    state.claudeSessionID = conversationID
                    coordinator.windowManager.setPaneStatesForPreview([state])

                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 786, processRuntimeID: "runtime-split-timing",
                        workspacePane: current.identity, paneID: splitPaneID, conversationID: conversationID,
                        displayName: "Orbie · \(current.info.windowName)", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    f.observations = [AgentWorkflowObservation(live)]

                    if route == "confirmResume" {
                        try await recovery.confirmResume(live)
                    } else if route == "checkPendingRestore" {
                        let verified = try #require(try await recovery.checkPendingRestore(agentID))
                        #expect(verified.conversationID == conversationID)
                    } else {
                        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: state)), processID: "786", runtimeID: "runtime-split-timing")
                        let snapshot = WorkspaceRecoveryPane(id: roleBeforeMove.identity.paneID, runtimeID: splitPaneID, directory: f.root.path, agent: descriptor, agentIdentity: identity)
                        try await recovery.captureSnapshot(
                            agentID,
                            pane: snapshot,
                            state: state,
                            detected: .init(path: f.root.path, pluginID: "codex", processIDs: ["786"]),
                            scanAvailable: true,
                            windowName: current.info.windowName,
                            runtimeID: { _ in "runtime-split-timing" }
                        )
                    }

                    if timing != "rename-moved-window-after-launch-lost-ack" {
                        for _ in 0..<100 {
                            if coordinator.roleResumeTitleSyncTasks[savedIntent.id] != nil || !renameCalls.value.isEmpty {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(10))
                        }
                    }
                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value
                    try await Task.sleep(for: .milliseconds(50))
                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value

                    #expect(launchAttempts.value == 1)
                    #expect(try await recovery.entry(agentID)?.intent == nil)
                    let finalRetained = try await tmux.captureWorkspacePane(target: project.paneId)
                    let finalMoved = try await tmux.captureWorkspacePane(target: splitPaneID)
                    if timing == "rename-moved-window-after-launch-lost-ack" {
                        #expect(finalRetained.info.windowName == "✦ Old Bot")
                        #expect(finalMoved.info.windowName == "Manual Orbiter")
                        #expect(renameCalls.value.isEmpty)
                    } else {
                        #expect(finalRetained.info.windowName == "Project title")
                        #expect(finalMoved.info.windowName == "✦ Lost Reply")
                        #expect(renameCalls.value == ["✦ Lost Reply"])
                    }
                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(
        arguments: [
            "edit-old-after-launch-in-flight",
            "edit-old-after-launch-lost-ack",
            "edit-new-revert-cli-restart",
            "edit-new-same-target-cli-restart",
        ],
        ["confirmResume", "checkPendingRestore", "captureSnapshot"]
    )
    func splitMigrationWithOverlappingRefreshUsesLiveWindowMembership(scenario: String, route: String) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                _ = try await launchTestRole(placement, tmux: tmux, token: UUID())

                let project = try await tmux.createSession(baseName: "project", width: 120, height: 40, firstWindowName: "✦ Old Bot")
                let siblingBefore = try await tmux.captureWorkspacePane(target: project.paneId)
                let splitPaneID = try await tmux.splitPane(project.paneId, horizontal: true)
                let roleBeforeMove = try await tmux.captureWorkspacePane(target: splitPaneID)
                #expect(roleBeforeMove.identity.windowID == siblingBefore.identity.windowID)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: roleBeforeMove.identity.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let launchAttempts = LockIsolated(0)
                let launchPaused = LockIsolated(false)
                let releaseLaunch = LockIsolated(false)
                let armRefreshPause = LockIsolated(false)
                let refreshPaused = LockIsolated(false)
                let releaseRefresh = LockIsolated(false)
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-split-refresh", serverPID: 207, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-split-refresh" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                        #expect(convID == conversationID)
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        try! await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0.append(title) } }
                        }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithInput = { path, arguments, environment, timeout, input in
                        let isRoleLaunch = String(data: input, encoding: .utf8)?.contains(AgentRoleRecovery.launchTokenOption) == true
                        if isRoleLaunch {
                            launchAttempts.withValue { $0 += 1 }
                        }
                        let result = try await runner.runWithInput(executable: path, arguments: arguments, environment: environment, timeout: timeout, input: input)
                        if isRoleLaunch {
                            if scenario == "edit-old-after-launch-in-flight" {
                                launchPaused.setValue(true)
                                while !releaseLaunch.value {
                                    try await Task.sleep(for: .milliseconds(10))
                                }
                            } else {
                                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("simulated lost launch ack".utf8))
                            }
                        }
                        return result
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", splitPaneID, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n787 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        let result = try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                        if armRefreshPause.value, arguments.contains("list-panes"), arguments.contains("-a") {
                            let shouldPause = refreshPaused.withValue { already in
                                if already {
                                    return false
                                }
                                already = true
                                return true
                            }
                            if shouldPause {
                                while !releaseRefresh.value {
                                    try await Task.sleep(for: .milliseconds(10))
                                }
                            }
                        }
                        return result
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", splitPaneID, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(roleBeforeMove.info)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    // Populate stale pre-move cache (@1 owns both %1 and %2) before restore.
                    let preMovePanes = await coordinator.tmuxService.refreshPanes()
                    coordinator.windowManager.updatePaneStates(from: preMovePanes)
                    #expect(coordinator.tmuxService.hasAuthoritativePaneSnapshot)

                    var restoreTask: Task<Void, Never>?
                    if scenario == "edit-old-after-launch-in-flight" {
                        restoreTask = Task {
                            await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                        }
                        for _ in 0..<200 where !launchPaused.value {
                            try await Task.sleep(for: .milliseconds(10))
                        }
                        #expect(launchPaused.value)
                    } else {
                        await #expect(throws: AgentRestartError.self) { try await recovery.restore(agentID) }
                    }

                    // Verify real tmux already split %2 into @2 while coordinator cache is still stale.
                    let retainedNow = try await tmux.captureWorkspacePane(target: project.paneId)
                    let movedNow = try await tmux.captureWorkspacePane(target: splitPaneID)
                    #expect(movedNow.identity.windowID != retainedNow.identity.windowID)
                    #expect(try await recovery.entry(agentID)?.intent?.pane == nil)

                    // Start an overlapping refreshPanes() and hold its list-panes -a return so
                    // refreshInFlight stays true with the stale pre-move cache during manual rename.
                    armRefreshPause.setValue(true)
                    let overlappingRefresh = Task {
                        _ = await coordinator.tmuxService.refreshPanes()
                    }
                    for _ in 0..<200 where !refreshPaused.value {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    #expect(refreshPaused.value)

                    let router = LiveAPIRequestRouter(
                        onWindowSetName: { windowId, name in
                            try await coordinator.renameCLIWindow(windowId, name: name)
                        }
                    )

                    if scenario == "edit-old-after-launch-in-flight" {
                        _ = try await coordinator.renameTerminalWindow(
                            retainedNow.info.stableWindowId,
                            name: "Project title",
                            expectedWorkspacePane: retainedNow.identity,
                            expectedAgentTarget: nil
                        )
                        let intentDuringRefresh = try #require(try await recovery.entry(agentID)?.intent)
                        #expect(intentDuringRefresh.title == "✦ Lost Reply")
                        #expect(intentDuringRefresh.titleSyncDone != true)
                    } else if scenario == "edit-old-after-launch-lost-ack" {
                        let response = await router.handleRequest(
                            JSONRPCRequest(id: "cli-old-refresh", method: "window.set_name", params: [
                                "window_id": .string(retainedNow.info.stableWindowId),
                                "name": .string("Project title"),
                            ])
                        )
                        #expect(response.error == nil)
                        let intentDuringRefresh = try #require(try await recovery.entry(agentID)?.intent)
                        #expect(intentDuringRefresh.title == "✦ Lost Reply")
                        #expect(intentDuringRefresh.titleSyncDone != true)
                    } else if scenario == "edit-new-revert-cli-restart" {
                        let first = await router.handleRequest(
                            JSONRPCRequest(id: "cli-new-1", method: "window.set_name", params: [
                                "window_id": .string(movedNow.info.stableWindowId),
                                "name": .string("Manual Bot"),
                            ])
                        )
                        #expect(first.error == nil)
                        let second = await router.handleRequest(
                            JSONRPCRequest(id: "cli-new-2", method: "window.set_name", params: [
                                "window_id": .string(movedNow.info.stableWindowId),
                                "name": .string("✦ Old Bot"),
                            ])
                        )
                        #expect(second.error == nil)
                        let intentAfterCLI = try #require(try await recovery.entry(agentID)?.intent)
                        #expect(intentAfterCLI.title == nil)
                        #expect(intentAfterCLI.titleSyncDone == true)
                    } else {
                        let direct = await router.handleRequest(
                            JSONRPCRequest(id: "cli-new-target", method: "window.set_name", params: [
                                "window_id": .string(movedNow.info.stableWindowId),
                                "name": .string("✦ Lost Reply"),
                            ])
                        )
                        #expect(direct.error == nil)
                        let intentAfterCLI = try #require(try await recovery.entry(agentID)?.intent)
                        #expect(intentAfterCLI.title == nil)
                        #expect(intentAfterCLI.titleSyncDone == true)
                    }

                    releaseRefresh.setValue(true)
                    await overlappingRefresh.value
                    if let restoreTask {
                        releaseLaunch.setValue(true)
                        await restoreTask.value
                    }

                    let simulateRestart = scenario == "edit-new-revert-cli-restart" || scenario == "edit-new-same-target-cli-restart"
                    let activeCoordinator: AppCoordinator
                    let activeRegistry: PluginRegistry
                    let activeRecovery: AgentRoleRecovery
                    if simulateRestart {
                        await registry.disable("codex")
                        let restarted = makeCoordinator(f, socket: socket)
                        restarted.tmuxService.zdotDirOverride = f.root.path
                        restarted.tmuxService.workflowInputGate = f.gate
                        restarted.orbieSessionPlacement = OrbieSessionPlacement(hostID: f.hostID, tmux: restarted.tmuxService)
                        restarted.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                        let newRegistry = PluginRegistry()
                        restarted.pluginRegistry = newRegistry
                        try await newRegistry.enable("codex", host: MockPluginHost(), env: .init(
                            pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                            settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                            marketplaceSource: f.root
                        ))
                        restarted.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                        activeCoordinator = restarted
                        activeRegistry = newRegistry
                        activeRecovery = try #require(restarted.agentRoleRecovery)
                    } else {
                        activeCoordinator = coordinator
                        activeRegistry = registry
                        activeRecovery = recovery
                    }

                    let savedIntent = try #require(try await activeRecovery.entry(agentID)?.intent)
                    let current = try await tmux.captureWorkspacePane(target: splitPaneID)
                    let refreshedPanes = await activeCoordinator.tmuxService.refreshPanes()
                    activeCoordinator.windowManager.updatePaneStates(from: refreshedPanes)
                    var state = try #require(activeCoordinator.windowManager.paneStates[splitPaneID])
                    state.agentSession = .init(paneId: splitPaneID, pluginID: "codex", state: .idle, processRuntimeID: "runtime-split-refresh")
                    state.claudeSessionID = conversationID
                    activeCoordinator.windowManager.setPaneStatesForPreview([state])

                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 787, processRuntimeID: "runtime-split-refresh",
                        workspacePane: current.identity, paneID: splitPaneID, conversationID: conversationID,
                        displayName: "Orbie · \(current.info.windowName)", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    f.observations = [AgentWorkflowObservation(live)]

                    if route == "confirmResume" {
                        try await activeRecovery.confirmResume(live)
                    } else if route == "checkPendingRestore" {
                        let verified = try #require(try await activeRecovery.checkPendingRestore(agentID))
                        #expect(verified.conversationID == conversationID)
                    } else {
                        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: state)), processID: "787", runtimeID: "runtime-split-refresh")
                        let snapshot = WorkspaceRecoveryPane(id: roleBeforeMove.identity.paneID, runtimeID: splitPaneID, directory: f.root.path, agent: descriptor, agentIdentity: identity)
                        try await activeRecovery.captureSnapshot(
                            agentID,
                            pane: snapshot,
                            state: state,
                            detected: .init(path: f.root.path, pluginID: "codex", processIDs: ["787"]),
                            scanAvailable: true,
                            windowName: current.info.windowName,
                            runtimeID: { _ in "runtime-split-refresh" }
                        )
                    }

                    if !simulateRestart {
                        for _ in 0..<100 {
                            if activeCoordinator.roleResumeTitleSyncTasks[savedIntent.id] != nil || !renameCalls.value.isEmpty {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(10))
                        }
                    }
                    await activeCoordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value
                    try await Task.sleep(for: .milliseconds(50))
                    await activeCoordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value

                    #expect(launchAttempts.value == 1)
                    #expect(try await activeRecovery.entry(agentID)?.intent == nil)
                    let finalRetained = try await tmux.captureWorkspacePane(target: project.paneId)
                    let finalMoved = try await tmux.captureWorkspacePane(target: splitPaneID)
                    if scenario == "edit-new-revert-cli-restart" {
                        #expect(finalRetained.info.windowName == "✦ Old Bot")
                        #expect(finalMoved.info.windowName == "✦ Old Bot")
                        #expect(renameCalls.value.isEmpty)
                    } else if scenario == "edit-new-same-target-cli-restart" {
                        #expect(finalRetained.info.windowName == "✦ Old Bot")
                        #expect(finalMoved.info.windowName == "✦ Lost Reply")
                        #expect(renameCalls.value.isEmpty)
                    } else {
                        #expect(finalRetained.info.windowName == "Project title")
                        #expect(finalMoved.info.windowName == "✦ Lost Reply")
                        #expect(renameCalls.value == ["✦ Lost Reply"])
                    }
                    await activeRegistry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test
    func resumedRoleTitleSyncWaitsForOverlappingBackgroundRefreshOnImmediateRestore() async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let shared = try await launchTestRole(placement, tmux: tmux, token: UUID())
                let source = try #require(tmux.panes.first { $0.workspaceIdentity?.isSamePane(as: shared) == true })
                let original = try #require(source.workspaceIdentity)
                try await tmux.renameWindow(target: source.stableWindowId, name: "✦ Old Bot", expectedWorkspacePane: original)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: original.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let launchAttempts = LockIsolated(0)
                let delayNextRefresh = LockIsolated(false)
                let refreshInFlightObserved = LockIsolated(false)
                let startBackgroundRefresh = LockIsolated<(@Sendable () -> Void)?>(nil)
                let backgroundTasks = LockIsolated<[Task<Void, Never>]>([])
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-immediate-bg", serverPID: 208, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-immediate-bg" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                        #expect(convID == conversationID)
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        try! await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0.append(title) } }
                        }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithInput = { path, arguments, environment, timeout, input in
                        if let script = String(data: input, encoding: .utf8), script.contains(AgentRoleRecovery.launchTokenOption) {
                            launchAttempts.withValue { $0 += 1 }
                        }
                        return try await runner.runWithInput(executable: path, arguments: arguments, environment: environment, timeout: timeout, input: input)
                    }
                    $0[ProcessRunner.self].runWithLaunch = { path, arguments, environment, timeout, launch in
                        let result = try await runner.runWithLaunch(executable: path, arguments: arguments, environment: environment, timeout: timeout, launch: launch)
                        if arguments.contains(where: { $0.contains("Lost Reply") }) {
                            delayNextRefresh.setValue(true)
                            startBackgroundRefresh.value?()
                            for _ in 0..<200 where !refreshInFlightObserved.value {
                                try await Task.sleep(for: .milliseconds(5))
                            }
                        }
                        return result
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", source.paneId, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n788 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        let result = try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                        if arguments.contains("list-panes"), arguments.contains("-a") {
                            let shouldDelay = delayNextRefresh.withValue { armed -> Bool in
                                guard armed else { return false }
                                armed = false
                                return true
                            }
                            if shouldDelay {
                                refreshInFlightObserved.setValue(true)
                                // Independently timed background refresh return (never waits for sync task).
                                try await Task.sleep(for: .milliseconds(120))
                            }
                        }
                        return result
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    startBackgroundRefresh.setValue {
                        let task = Task { @MainActor in
                            _ = await coordinator.tmuxService.refreshPanes()
                        }
                        backgroundTasks.withValue { $0.append(task) }
                    }
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", source.paneId, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(source)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    // Populate stale "✦ Old Bot" cache before restore and make live observation ready immediately.
                    let initialPanes = await coordinator.tmuxService.refreshPanes()
                    coordinator.windowManager.updatePaneStates(from: initialPanes)
                    var state = try #require(coordinator.windowManager.paneStates[source.paneId])
                    state.agentSession = .init(paneId: source.paneId, pluginID: "codex", state: .idle, processRuntimeID: "runtime-immediate-bg")
                    state.claudeSessionID = conversationID
                    coordinator.windowManager.setPaneStatesForPreview([state])

                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 788, processRuntimeID: "runtime-immediate-bg",
                        workspacePane: original, paneID: source.paneId, conversationID: conversationID,
                        displayName: "Orbie · ✦ Old Bot", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    f.observations = [AgentWorkflowObservation(live)]

                    let restored = try await recovery.restore(agentID)
                    #expect(restored.conversationID == conversationID)
                    #expect(refreshInFlightObserved.value)

                    for _ in 0..<100 {
                        if !coordinator.roleResumeTitleSyncTasks.isEmpty || !renameCalls.value.isEmpty {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    for task in coordinator.roleResumeTitleSyncTasks.values {
                        await task.value
                    }
                    for bg in backgroundTasks.value {
                        await bg.value
                    }

                    #expect(launchAttempts.value == 1)
                    #expect(try await tmux.captureWorkspacePane(target: source.paneId).info.windowName == "✦ Lost Reply")
                    #expect(renameCalls.value == ["✦ Lost Reply"])
                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(
        arguments: [
            "normal-delayed",
            "launch-lost-ack-compensation",
            "window-rename-not-sent-compensation",
            "manual-rename-during-refresh-wait",
        ],
        ["confirmResume", "checkPendingRestore", "captureSnapshot"]
    )
    func resumedRoleTitleSyncWaitsForOverlappingBackgroundRefreshAcrossConfirmationRoutes(scenario: String, route: String) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                let shared = try await launchTestRole(placement, tmux: tmux, token: UUID())
                let source = try #require(tmux.panes.first { $0.workspaceIdentity?.isSamePane(as: shared) == true })
                let original = try #require(source.workspaceIdentity)
                try await tmux.renameWindow(target: source.stableWindowId, name: "✦ Old Bot", expectedWorkspacePane: original)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: original.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let launchAttempts = LockIsolated(0)
                let failedFirstWindowRename = LockIsolated(false)
                let delayNextRefresh = LockIsolated(false)
                let refreshInFlightObserved = LockIsolated(false)
                let startBackgroundRefresh = LockIsolated<(@Sendable () -> Void)?>(nil)
                let backgroundTasks = LockIsolated<[Task<Void, Never>]>([])
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-delayed-bg", serverPID: 209, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )
                let refreshDelayMs = scenario == "manual-rename-during-refresh-wait" ? 220 : 120

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-delayed-bg" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                        #expect(convID == conversationID)
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        try! await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0.append(title) } }
                        }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithInput = { path, arguments, environment, timeout, input in
                        let isRoleLaunch = String(data: input, encoding: .utf8)?.contains(AgentRoleRecovery.launchTokenOption) == true
                        if isRoleLaunch {
                            launchAttempts.withValue { $0 += 1 }
                        }
                        let result = try await runner.runWithInput(executable: path, arguments: arguments, environment: environment, timeout: timeout, input: input)
                        if isRoleLaunch, scenario == "launch-lost-ack-compensation" {
                            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("simulated lost launch ack".utf8))
                        }
                        return result
                    }
                    $0[ProcessRunner.self].runWithLaunch = { path, arguments, environment, timeout, launch in
                        if arguments.contains(where: { $0.contains("Lost Reply") }) {
                            if scenario == "window-rename-not-sent-compensation" {
                                let shouldFail = failedFirstWindowRename.withValue { already -> Bool in
                                    if already {
                                        return false
                                    }
                                    already = true
                                    return true
                                }
                                if shouldFail {
                                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("simulated rename not sent".utf8))
                                }
                            }
                            let result = try await runner.runWithLaunch(executable: path, arguments: arguments, environment: environment, timeout: timeout, launch: launch)
                            if scenario == "launch-lost-ack-compensation" || scenario == "window-rename-not-sent-compensation" {
                                delayNextRefresh.setValue(true)
                                startBackgroundRefresh.value?()
                                for _ in 0..<200 where !refreshInFlightObserved.value {
                                    try await Task.sleep(for: .milliseconds(5))
                                }
                            }
                            return result
                        }
                        return try await runner.runWithLaunch(executable: path, arguments: arguments, environment: environment, timeout: timeout, launch: launch)
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", source.paneId, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n789 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        let result = try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                        if arguments.contains("list-panes"), arguments.contains("-a") {
                            let shouldDelay = delayNextRefresh.withValue { armed -> Bool in
                                guard armed else { return false }
                                armed = false
                                return true
                            }
                            if shouldDelay {
                                refreshInFlightObserved.setValue(true)
                                // Independently timed background refresh return (never waits for sync task).
                                try await Task.sleep(for: .milliseconds(refreshDelayMs))
                            }
                        }
                        return result
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    startBackgroundRefresh.setValue {
                        let task = Task { @MainActor in
                            _ = await coordinator.tmuxService.refreshPanes()
                        }
                        backgroundTasks.withValue { $0.append(task) }
                    }
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", source.paneId, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(source)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    // Populate stale "✦ Old Bot" cache before restore.
                    let initialPanes = await coordinator.tmuxService.refreshPanes()
                    coordinator.windowManager.updatePaneStates(from: initialPanes)

                    if scenario == "launch-lost-ack-compensation" {
                        await #expect(throws: AgentRestartError.self) { try await recovery.restore(agentID) }
                    } else {
                        await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                    }

                    let savedIntent = try #require(try await recovery.entry(agentID)?.intent)
                    var state = try #require(coordinator.windowManager.paneStates[source.paneId])
                    // Keep stale "✦ Old Bot" title in cache right before confirmation.
                    state.windowName = "✦ Old Bot"
                    state.agentSession = .init(paneId: source.paneId, pluginID: "codex", state: .idle, processRuntimeID: "runtime-delayed-bg")
                    state.claudeSessionID = conversationID
                    coordinator.windowManager.setPaneStatesForPreview([state])

                    if scenario == "normal-delayed" || scenario == "manual-rename-during-refresh-wait" {
                        delayNextRefresh.setValue(true)
                        startBackgroundRefresh.value?()
                        for _ in 0..<200 where !refreshInFlightObserved.value {
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        #expect(refreshInFlightObserved.value)
                    }

                    let current = try await tmux.captureWorkspacePane(target: source.paneId)
                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 789, processRuntimeID: "runtime-delayed-bg",
                        workspacePane: current.identity, paneID: source.paneId, conversationID: conversationID,
                        displayName: "Orbie · \(current.info.windowName)", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    f.observations = [AgentWorkflowObservation(live)]

                    if route == "confirmResume" {
                        try await recovery.confirmResume(live)
                    } else if route == "checkPendingRestore" {
                        let verified = try #require(try await recovery.checkPendingRestore(agentID))
                        #expect(verified.conversationID == conversationID)
                    } else {
                        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: state)), processID: "789", runtimeID: "runtime-delayed-bg")
                        let snapshot = WorkspaceRecoveryPane(id: original.paneID, runtimeID: source.paneId, directory: f.root.path, agent: descriptor, agentIdentity: identity)
                        try await recovery.captureSnapshot(
                            agentID,
                            pane: snapshot,
                            state: state,
                            detected: .init(path: f.root.path, pluginID: "codex", processIDs: ["789"]),
                            scanAvailable: true,
                            windowName: current.info.windowName,
                            runtimeID: { _ in "runtime-delayed-bg" }
                        )
                    }

                    for _ in 0..<100 {
                        if coordinator.roleResumeTitleSyncTasks[savedIntent.id] != nil || !renameCalls.value.isEmpty {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(5))
                    }

                    if scenario == "manual-rename-during-refresh-wait" {
                        // User manually renames while post-resume sync is awaiting the background refresh.
                        try await Task.sleep(for: .milliseconds(30))
                        _ = try await coordinator.renameTerminalWindow(
                            source.stableWindowId,
                            name: "Manual Choice",
                            expectedWorkspacePane: original,
                            expectedAgentTarget: nil
                        )
                    }

                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value
                    for bg in backgroundTasks.value {
                        await bg.value
                    }
                    try await Task.sleep(for: .milliseconds(30))
                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value

                    #expect(launchAttempts.value == 1)
                    #expect(refreshInFlightObserved.value)
                    #expect(try await recovery.entry(agentID)?.intent == nil)
                    let finalPane = try await tmux.captureWorkspacePane(target: source.paneId)
                    if scenario == "manual-rename-during-refresh-wait" {
                        #expect(finalPane.info.windowName == "Manual Choice")
                        #expect(coordinator.windowRenameTitles[original.windowID] == "Manual Choice")
                        #expect(renameCalls.value.isEmpty)
                    } else {
                        #expect(finalPane.info.windowName == "✦ Lost Reply")
                        #expect(renameCalls.value == ["✦ Lost Reply"])
                    }
                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test
    func splitMigrationSameTitleImmediateConfirmWaitsForStaleWindowCache() async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                _ = try await launchTestRole(placement, tmux: tmux, token: UUID())

                let project = try await tmux.createSession(baseName: "project", width: 120, height: 40, firstWindowName: "✦ Lost Reply")
                let siblingBefore = try await tmux.captureWorkspacePane(target: project.paneId)
                let splitPaneID = try await tmux.splitPane(project.paneId, horizontal: true)
                let roleBeforeMove = try await tmux.captureWorkspacePane(target: splitPaneID)
                #expect(roleBeforeMove.identity.windowID == siblingBefore.identity.windowID)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: roleBeforeMove.identity.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let launchAttempts = LockIsolated(0)
                let delayNextRefresh = LockIsolated(false)
                let refreshInFlightObserved = LockIsolated(false)
                let startBackgroundRefresh = LockIsolated<(@Sendable () -> Void)?>(nil)
                let publishLiveAfterLaunch = LockIsolated<(@Sendable () async -> Void)?>(nil)
                let backgroundTasks = LockIsolated<[Task<Void, Never>]>([])
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-split-immediate", serverPID: 210, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-split-immediate" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                        #expect(convID == conversationID)
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        try! await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0.append(title) } }
                        }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithInput = { path, arguments, environment, timeout, input in
                        let isRoleLaunch = String(data: input, encoding: .utf8)?.contains(AgentRoleRecovery.launchTokenOption) == true
                        if isRoleLaunch {
                            launchAttempts.withValue { $0 += 1 }
                        }
                        let result = try await runner.runWithInput(executable: path, arguments: arguments, environment: environment, timeout: timeout, input: input)
                        if isRoleLaunch {
                            await publishLiveAfterLaunch.value?()
                            delayNextRefresh.setValue(true)
                            startBackgroundRefresh.value?()
                            for _ in 0..<200 where !refreshInFlightObserved.value {
                                try await Task.sleep(for: .milliseconds(5))
                            }
                        }
                        return result
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", splitPaneID, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n790 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        let result = try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                        if arguments.contains("list-panes"), arguments.contains("-a") {
                            let shouldDelay = delayNextRefresh.withValue { armed -> Bool in
                                guard armed else { return false }
                                armed = false
                                return true
                            }
                            if shouldDelay {
                                refreshInFlightObserved.setValue(true)
                                try await Task.sleep(for: .milliseconds(150))
                            }
                        }
                        return result
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    startBackgroundRefresh.setValue {
                        let task = Task { @MainActor in
                            _ = await coordinator.tmuxService.refreshPanes()
                        }
                        backgroundTasks.withValue { $0.append(task) }
                    }
                    publishLiveAfterLaunch.setValue {
                        if let moved = try? await tmux.captureWorkspacePane(target: splitPaneID) {
                            await MainActor.run {
                                let live = AgentWorkflowInstance(
                                    id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 790, processRuntimeID: "runtime-split-immediate",
                                    workspacePane: moved.identity, paneID: splitPaneID, conversationID: conversationID,
                                    displayName: "Orbie · ✦ Lost Reply", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                                )
                                f.observations = [AgentWorkflowObservation(live)]
                            }
                        }
                    }
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", splitPaneID, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(roleBeforeMove.info)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    // Populate stale pre-move @1 cache with identical title "✦ Lost Reply".
                    let preMovePanes = await coordinator.tmuxService.refreshPanes()
                    coordinator.windowManager.updatePaneStates(from: preMovePanes)
                    var staleState = try #require(coordinator.windowManager.paneStates[splitPaneID])
                    staleState.agentSession = .init(paneId: splitPaneID, pluginID: "codex", state: .idle, processRuntimeID: "runtime-split-immediate")
                    staleState.claudeSessionID = conversationID
                    coordinator.windowManager.setPaneStatesForPreview([staleState])
                    #expect(coordinator.windowManager.paneStates[splitPaneID]?.workspaceIdentity?.windowID == roleBeforeMove.identity.windowID)

                    let restored = try await recovery.restore(agentID)
                    #expect(restored.conversationID == conversationID)
                    #expect(restored.workspacePane.windowID != roleBeforeMove.identity.windowID)
                    #expect(refreshInFlightObserved.value)

                    for _ in 0..<100 {
                        if !coordinator.roleResumeTitleSyncTasks.isEmpty || !renameCalls.value.isEmpty {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    for task in coordinator.roleResumeTitleSyncTasks.values {
                        await task.value
                    }
                    for bg in backgroundTasks.value {
                        await bg.value
                    }

                    // Re-confirming must not replay the native rename.
                    try await recovery.confirmResume(restored)
                    try await Task.sleep(for: .milliseconds(30))
                    for task in coordinator.roleResumeTitleSyncTasks.values {
                        await task.value
                    }

                    #expect(launchAttempts.value == 1)
                    #expect(try await recovery.entry(agentID)?.intent == nil)
                    let finalMoved = try await tmux.captureWorkspacePane(target: splitPaneID)
                    #expect(finalMoved.identity.windowID != roleBeforeMove.identity.windowID)
                    #expect(finalMoved.info.windowName == "✦ Lost Reply")
                    #expect(renameCalls.value == ["✦ Lost Reply"])
                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(
        arguments: [
            "same-title-normal",
            "same-title-launch-lost-ack",
            "old-title-launch-lost-ack",
            "same-title-manual-rename-during-wait",
        ],
        ["confirmResume", "checkPendingRestore", "captureSnapshot"]
    )
    func splitMigrationStaleWindowCacheSyncsAndHonorsManualRename(scenario: String, route: String) async throws {
        try await withTmux { tmux, _, socket in
            let f = try await AgentInteractionTestSupport()
            do {
                tmux.zdotDirOverride = f.root.path
                let placement = OrbieSessionPlacement(hostID: f.hostID, tmux: tmux)
                _ = try await launchTestRole(placement, tmux: tmux, token: UUID())

                let initialTitle = scenario == "old-title-launch-lost-ack" ? "✦ Old Bot" : "✦ Lost Reply"
                let project = try await tmux.createSession(baseName: "project", width: 120, height: 40, firstWindowName: initialTitle)
                let siblingBefore = try await tmux.captureWorkspacePane(target: project.paneId)
                let splitPaneID = try await tmux.splitPane(project.paneId, horizontal: true)
                let roleBeforeMove = try await tmux.captureWorkspacePane(target: splitPaneID)
                #expect(roleBeforeMove.identity.windowID == siblingBefore.identity.windowID)

                var bot = OrbiterBot()
                bot.icon = "✦"
                bot.name = "Lost Reply"
                bot.directory = f.root.path
                let agentID = AgentID(hostID: f.hostID, paneID: roleBeforeMove.identity.paneID)
                try await OrbiterStore(paths: f.paths, hostID: f.hostID).save(.init(hostID: f.hostID, agents: [OrbiterRecord(bot: bot, agentID: agentID)]))

                let executable = f.root.appendingPathComponent("fixture-codex")
                try "#!/bin/sh\nexec /bin/cat\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

                let runner = ProcessRunner.liveValue
                let launchAttempts = LockIsolated(0)
                let delayNextRefresh = LockIsolated(false)
                let refreshInFlightObserved = LockIsolated(false)
                let startBackgroundRefresh = LockIsolated<(@Sendable () -> Void)?>(nil)
                let backgroundTasks = LockIsolated<[Task<Void, Never>]>([])
                let renameCalls = LockIsolated<[String]>([])
                let conversationID = UUID().uuidString
                let caps = CodexNativeControlCapabilities(threadNameSet: true, threadSettingsUpdate: true, modelList: true, threadReadSettings: true)
                let nativeBinding = CodexNativeChatBinding(
                    runtimeID: "runtime-split-stale", serverPID: 211, serverRuntimeID: "sr", socketPath: "/tmp/s",
                    conversationID: conversationID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
                    controlCapabilities: caps
                )
                let isLostAck = scenario == "same-title-launch-lost-ack" || scenario == "old-title-launch-lost-ack"
                let refreshDelayMs = scenario == "same-title-manual-rename-during-wait" ? 220 : 150

                try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in f.root.path }
                    $0[RoomDirectoryClient.self].resolve = { $0 }
                    $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime-split-stale" }
                    $0[CodexNativeChatClient.self].binding = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeBinding }
                    $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                        #expect(convID == conversationID)
                        let title = try! String(contentsOf: titleFile, encoding: .utf8)
                        try! await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0.append(title) } }
                        }
                        return .applied(title)
                    }
                    $0[ProcessRunner.self].runWithInput = { path, arguments, environment, timeout, input in
                        let isRoleLaunch = String(data: input, encoding: .utf8)?.contains(AgentRoleRecovery.launchTokenOption) == true
                        if isRoleLaunch {
                            launchAttempts.withValue { $0 += 1 }
                        }
                        let result = try await runner.runWithInput(executable: path, arguments: arguments, environment: environment, timeout: timeout, input: input)
                        if isRoleLaunch, isLostAck {
                            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("simulated lost launch ack".utf8))
                        }
                        return result
                    }
                    $0[ProcessRunner.self].run = { path, arguments, environment, timeout in
                        if path == "/bin/ps", arguments == ["-eo", "pid,ppid,comm"] {
                            let panePID = try await runner.run(executable: "/opt/homebrew/bin/tmux", arguments: ["-S", socket, "display-message", "-p", "-t", splitPaneID, "#{pane_pid}"], environment: ["TMUX": "", "TMUX_PANE": ""], timeout: 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n\(panePID) 1 zsh\n791 \(panePID) codex\n".utf8), stderr: Data())
                        }
                        let result = try await runner.run(executable: path, arguments: arguments, environment: environment, timeout: timeout)
                        if arguments.contains("list-panes"), arguments.contains("-a") {
                            let shouldDelay = delayNextRefresh.withValue { armed -> Bool in
                                guard armed else { return false }
                                armed = false
                                return true
                            }
                            if shouldDelay {
                                refreshInFlightObserved.setValue(true)
                                try await Task.sleep(for: .milliseconds(refreshDelayMs))
                            }
                        }
                        return result
                    }
                } operation: {
                    let coordinator = makeCoordinator(f, socket: socket)
                    coordinator.tmuxService.zdotDirOverride = f.root.path
                    coordinator.tmuxService.workflowInputGate = f.gate
                    coordinator.orbieSessionPlacement = placement
                    coordinator.roleResumeTitleSyncRetryDelays = [.milliseconds(20)]
                    startBackgroundRefresh.setValue {
                        let task = Task { @MainActor in
                            _ = await coordinator.tmuxService.refreshPanes()
                        }
                        backgroundTasks.withValue { $0.append(task) }
                    }
                    let registry = PluginRegistry()
                    coordinator.pluginRegistry = registry
                    try await registry.enable("codex", host: MockPluginHost(), env: .init(
                        pluginRoot: f.root, stateDir: f.root, appVersion: "test",
                        settings: JSONEncoder().encode(CodexSettings(commandPath: executable.path, exportTelemetry: false)),
                        marketplaceSource: f.root
                    ))
                    coordinator.setupAgentRoleRecovery(hostID: f.hostID, paths: f.paths)
                    let recovery = try #require(coordinator.agentRoleRecovery)
                    let descriptor = AgentResumeDescriptor(
                        pluginID: "codex", sessionID: conversationID, projectPath: f.root.path,
                        configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: executable.path
                    )
                    try await recovery.capture(agentID, descriptor: descriptor, invalidated: false)

                    let stopped = try await tmux.runTmuxCommand(["respawn-pane", "-k", "-t", splitPaneID, "/bin/zsh", "-f"])
                    try #require(stopped.isSuccess)
                    for _ in 0..<100 {
                        do {
                            _ = try await coordinator.tmuxService.stoppedRoleSnapshot(roleBeforeMove.info)
                            break
                        } catch { try await Task.sleep(for: .milliseconds(10)) }
                    }

                    // Populate stale pre-move @1 cache before restore and intentionally keep it unrefreshed.
                    let preMovePanes = await coordinator.tmuxService.refreshPanes()
                    coordinator.windowManager.updatePaneStates(from: preMovePanes)
                    var staleState = try #require(coordinator.windowManager.paneStates[splitPaneID])
                    #expect(staleState.workspaceIdentity?.windowID == roleBeforeMove.identity.windowID)

                    if isLostAck {
                        await #expect(throws: AgentRestartError.self) { try await recovery.restore(agentID) }
                    } else {
                        await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(agentID) }
                    }

                    let moved = try await tmux.captureWorkspacePane(target: splitPaneID)
                    #expect(moved.identity.windowID != roleBeforeMove.identity.windowID)
                    let savedIntent = try #require(try await recovery.entry(agentID)?.intent)

                    // Attach live agent metadata onto the still-stale @1 cached PaneState (no post-move refresh).
                    staleState.agentSession = .init(paneId: splitPaneID, pluginID: "codex", state: .idle, processRuntimeID: "runtime-split-stale")
                    staleState.claudeSessionID = conversationID
                    coordinator.windowManager.setPaneStatesForPreview([staleState])
                    #expect(coordinator.windowManager.paneStates[splitPaneID]?.workspaceIdentity?.windowID == roleBeforeMove.identity.windowID)

                    if !isLostAck {
                        delayNextRefresh.setValue(true)
                        startBackgroundRefresh.value?()
                        for _ in 0..<200 where !refreshInFlightObserved.value {
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        #expect(refreshInFlightObserved.value)
                    }

                    let live = AgentWorkflowInstance(
                        id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 791, processRuntimeID: "runtime-split-stale",
                        workspacePane: moved.identity, paneID: splitPaneID, conversationID: conversationID,
                        displayName: "Orbie · \(moved.info.windowName)", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
                    )
                    f.observations = [AgentWorkflowObservation(live)]

                    if route == "confirmResume" {
                        try await recovery.confirmResume(live)
                    } else if route == "checkPendingRestore" {
                        let verified = try #require(try await recovery.checkPendingRestore(agentID))
                        #expect(verified.conversationID == conversationID)
                    } else {
                        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: staleState)), processID: "791", runtimeID: "runtime-split-stale")
                        let snapshot = WorkspaceRecoveryPane(id: roleBeforeMove.identity.paneID, runtimeID: splitPaneID, directory: f.root.path, agent: descriptor, agentIdentity: identity)
                        try await recovery.captureSnapshot(
                            agentID,
                            pane: snapshot,
                            state: staleState,
                            detected: .init(path: f.root.path, pluginID: "codex", processIDs: ["791"]),
                            scanAvailable: true,
                            windowName: staleState.windowName,
                            runtimeID: { _ in "runtime-split-stale" }
                        )
                    }

                    for _ in 0..<100 {
                        if coordinator.roleResumeTitleSyncTasks[savedIntent.id] != nil || !renameCalls.value.isEmpty {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(5))
                    }

                    if scenario == "same-title-manual-rename-during-wait" {
                        try await Task.sleep(for: .milliseconds(30))
                        _ = try await coordinator.renameTerminalWindow(
                            moved.info.stableWindowId,
                            name: "Manual Choice",
                            expectedWorkspacePane: moved.identity,
                            expectedAgentTarget: nil
                        )
                    }

                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value
                    for bg in backgroundTasks.value {
                        await bg.value
                    }
                    try await Task.sleep(for: .milliseconds(30))
                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value

                    // Duplicate confirmation must not replay.
                    try await recovery.confirmResume(live)
                    try await Task.sleep(for: .milliseconds(30))
                    await coordinator.roleResumeTitleSyncTasks[savedIntent.id]?.value

                    #expect(launchAttempts.value == 1)
                    #expect(try await recovery.entry(agentID)?.intent == nil)
                    let finalMoved = try await tmux.captureWorkspacePane(target: splitPaneID)
                    #expect(finalMoved.identity.windowID == moved.identity.windowID)
                    if scenario == "same-title-manual-rename-during-wait" {
                        #expect(finalMoved.info.windowName == "Manual Choice")
                        #expect(coordinator.windowRenameTitles[moved.identity.windowID] == "Manual Choice")
                        #expect(renameCalls.value.isEmpty)
                    } else {
                        #expect(finalMoved.info.windowName == "✦ Lost Reply")
                        #expect(renameCalls.value == ["✦ Lost Reply"])
                    }
                    await registry.disable("codex")
                }
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    private func withTmux(_ body: @MainActor (TmuxService, UUID, String) async throws -> Void) async throws {
        let binary = "/opt/homebrew/bin/tmux"
        try #require(FileManager.default.isExecutableFile(atPath: binary))
        let root = URL(fileURLWithPath: "/tmp/ctrlx-role-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let socket = root.appendingPathComponent("tmux.sock").path
        let runner = ProcessRunner.liveValue
        do {
            try await withDependencies {
                $0[ProcessRunner.self] = runner
            } operation: {
                let tmux = TmuxService(tmuxPath: binary, socketPath: socket)
                try await body(tmux, UUID(), socket)
            }
        } catch {
            _ = try? await runner.run(binary, ["-S", socket, "kill-server"], nil, nil)
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        _ = try await runner.run(binary, ["-S", socket, "kill-server"], nil, nil)
        try FileManager.default.removeItem(at: root)
    }
}

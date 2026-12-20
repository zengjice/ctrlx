import CodexPluginCore
import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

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
